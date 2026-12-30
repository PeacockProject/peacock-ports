/* peacock-oobe — PeacockOS base first-boot OOBE + headless blueprint applier.
 *
 * This file implements the HEADLESS --apply mode (no LVGL): fetch + minisign-verify a flavor
 * blueprint and its step scripts, then run the stages, emitting the STEP/PROGRESS/LOG/DONE/ERROR
 * line-protocol on stdout. The framebuffer UI mode (first boot) links the SAME blueprint engine and
 * renders that protocol as a progress bar (P5); the builder execs --apply at build time (P6); PRP
 * runs install.toml via its own embedded copy of the engine (separate recovery image).
 *
 *   peacock-oobe --apply --kind install|oobe --root <path>
 *       ( --base <url> --pubkey <file> | --local <dir> )
 *       [--answers <file>] [--set key=val]... [--secret key=val]... [--secret-fd <fd>]
 *
 * --base fetches+verifies <base>/{install,configure}.toml and each step's <base>/<script>; --local
 * runs an already-present (trusted) blueprint dir. --secret values become $ANS_<key> for the run
 * only and are never written to the answers store (passwords). --secret-fd reads the same
 * key=value lines from an inherited pipe so the framebuffer wizard never puts a password in argv.
 */
#define _POSIX_C_SOURCE 200809L
#include "blueprint.h"
#include "bp_verify.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>

#define WORKDIR "/tmp/peacock-oobe-bp"

/* WORKDIR survives a Retry. Reuse a cached copy only if its signature still verifies: re-fetching
 * every tiny script from a slow or flaky mirror is what made Retry feel like it started over. */
static int cached_verified(const char *path, const char *pubkey, char *err, size_t errsz) {
	char sig[700];
	snprintf(sig, sizeof sig, "%s.sig", path);
	if (access(path, R_OK) != 0 || access(sig, R_OK) != 0) return 0;
	return bp_verify_file(path, sig, pubkey, err, errsz) == 0;
}

/* fbdev UI entry (oobe_uimain.c) — runs the first-boot wizard when invoked without --apply. */
int oobe_run_ui(const char *root, int scale, const char *fbdev, const char *answers_file, int menu_argc, char **menu_argv);

static void usage(void) {
	fprintf(stderr,
	    "usage: peacock-oobe --apply --kind install|oobe --root <path>\n"
	    "         ( --base <url> --pubkey <file> | --local <dir> )\n"
	    "         [--answers <file>] [--set key=val]... [--secret key=val]... [--secret-fd <fd>]\n"
	    "       peacock-oobe --fetch-verify <url> <pubkey> <out>\n");
}

/* split "key=val" in place; returns 1 on success */
static int kv(char *s, char **k, char **v) {
	char *e = strchr(s, '=');
	if (!e) return 0;
	*e = '\0';
	*k = s;
	*v = e + 1;
	return 1;
}

/* Headless apply may be given only a partial answer set (the UI persists most answers, but the
 * builder and PRP often pass just --set overrides). Seed each declared default before any stage
 * runs so scripts never see an empty $ANS_* for a value the blueprint can supply. Defaults may
 * reference other answers, so repeat until stable (bounded by the stage count). Passwords are
 * never seeded — they must come from --secret and must not enter the answers store. */
static void seed_defaults(const bp_blueprint *bp, bp_answers *a) {
	for (size_t pass = 0; pass <= bp->n_stages; pass++) {
		int changed = 0;
		for (size_t s = 0; s < bp->n_stages; s++) {
			const bp_stage *st = &bp->stages[s];
			if (!bp_when_eval(st->when, a)) continue;
			for (size_t f = 0; f < st->n_fields; f++) {
				const bp_field *fd = &st->fields[f];
				if (!fd->key || !fd->def || !*fd->def) continue;
				if (fd->type == BP_FIELD_PASSWORD || fd->type == BP_FIELD_INFO) continue;
				if (fd->when && !bp_when_eval(fd->when, a)) continue;
				if (bp_answers_get(a, fd->key)) continue;
				char *v = bp_expand(fd->def, a);
				if (v && *v) { bp_answers_set(a, fd->key, v); changed = 1; }
				free(v);
			}
		}
		if (!changed) break;
	}
}

/* An answer is present if it is in the store or was passed as this run's --secret. */
static const char *answer_for(const bp_answers *a, const char *key,
                              char *const *sec_k, char *const *sec_v, size_t n_sec) {
	const char *v = bp_answers_get(a, key);
	if (v && *v) return v;
	for (size_t i = 0; i < n_sec; i++) {
		if (!strcmp(sec_k[i], key) && sec_v[i] && *sec_v[i]) return sec_v[i];
	}
	return NULL;
}

/* Refuse to run a stage whose required fields were never answered. Without this an empty
 * $ANS_USER sends account.sh down a broken path and fails with a cryptic script error deep in
 * the stage; the line protocol gives the UI something actionable instead. */
static const char *missing_required(const bp_stage *st, const bp_answers *a,
                                    char *const *sec_k, char *const *sec_v, size_t n_sec) {
	for (size_t f = 0; f < st->n_fields; f++) {
		const bp_field *fd = &st->fields[f];
		if (!fd->required || !fd->key || fd->type == BP_FIELD_INFO) continue;
		if (fd->when && !bp_when_eval(fd->when, a)) continue;
		if (!answer_for(a, fd->key, sec_k, sec_v, n_sec)) return fd->key;
	}
	return NULL;
}

int main(int argc, char **argv) {
	/* peacock-init (PID1, early boot) hands us an empty $PATH, so every child we fork (curl/wget for
	 * the blueprint fetch, the configure scripts, the netdbg helper) fails with "not found". Set a
	 * real PATH for ourselves + all children. */
	if (!getenv("PATH") || !*getenv("PATH"))
		setenv("PATH", "/usr/bin:/bin:/usr/sbin:/sbin", 1);

	const char *kind = NULL, *root = "/", *base = NULL, *pubkey = NULL, *local = NULL,
	           *answers_file = NULL;
	int apply = 0, ui_scale = 0; /* 0 = auto-detect DPI from the panel width */
	const char *ui_fbdev = NULL;
	int secret_fd = -1;
	/* Internal helper: fetch+verify one file in a fresh process. The LVGL wizard
	 * execs this instead of running crypto/stdio in a fork child. */
	int fetch_verify = 0;
	const char *fv_url = NULL, *fv_pubkey = NULL, *fv_out = NULL;
	char *set_k[64], *set_v[64];
	size_t n_set = 0;
	char *sec_k[32], *sec_v[32];
	size_t n_sec = 0;

	if (argc > 1 && !strcmp(argv[1], "--boot-menu"))
		return oobe_run_ui(NULL, 0, getenv("PEACOCK_FBDEV"), NULL, argc - 2, argv + 2);

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--apply")) apply = 1;
		else if (!strcmp(argv[i], "--kind") && i + 1 < argc) kind = argv[++i];
		else if (!strcmp(argv[i], "--root") && i + 1 < argc) root = argv[++i];
		else if (!strcmp(argv[i], "--base") && i + 1 < argc) base = argv[++i];
		else if (!strcmp(argv[i], "--pubkey") && i + 1 < argc) pubkey = argv[++i];
		else if (!strcmp(argv[i], "--local") && i + 1 < argc) local = argv[++i];
		else if (!strcmp(argv[i], "--answers") && i + 1 < argc) answers_file = argv[++i];
		else if (!strcmp(argv[i], "--set") && i + 1 < argc) {
			char *k, *v;
			if (kv(argv[++i], &k, &v) && n_set < 64) { set_k[n_set] = k; set_v[n_set] = v; n_set++; }
		} else if (!strcmp(argv[i], "--secret") && i + 1 < argc) {
			char *k, *v;
			if (kv(argv[++i], &k, &v) && n_sec < 32) { sec_k[n_sec] = k; sec_v[n_sec] = v; n_sec++; }
		} else if (!strcmp(argv[i], "--secret-fd") && i + 1 < argc) {
			secret_fd = atoi(argv[++i]);
		} else if (!strcmp(argv[i], "--scale") && i + 1 < argc) {
			ui_scale = atoi(argv[++i]);
		} else if (!strcmp(argv[i], "--fbdev") && i + 1 < argc) {
			ui_fbdev = argv[++i];
		} else if (!strcmp(argv[i], "--fetch-verify")) {
			if (i + 3 >= argc) { usage(); return 2; }
			fetch_verify = 1;
			fv_url = argv[++i];
			fv_pubkey = argv[++i];
			fv_out = argv[++i];
		} else {
			fprintf(stderr, "peacock-oobe: unknown arg %s\n", argv[i]);
			usage();
			return 2;
		}
	}

	/* Fetch+verify helper: no LVGL, no threads, no inherited UI state. */
	if (fetch_verify) {
		char err[256];
		if (!fv_url || !fv_pubkey || !fv_out) return 2;
		if (bp_fetch_verify(fv_url, fv_pubkey, fv_out, err, sizeof err) != 0) {
			fprintf(stderr, "peacock-oobe: fetch-verify: %s\n", err);
			return 1;
		}
		return 0;
	}

	/* no --apply: first-boot fbdev UI. peacock-init passes the per-flavor
	 * answers path so a newly added flavor gets its own wizard state. */
	if (!apply) return oobe_run_ui(root, ui_scale, ui_fbdev, answers_file, 0, NULL);

	/* The fbdev wizard hands secrets over an inherited pipe rather than argv, so a password never
	 * shows up in /proc/<pid>/cmdline. Lines are key=value and join this run's --secret set. */
	if (secret_fd >= 0) {
		FILE *sf = fdopen(secret_fd, "r");
		if (sf) {
			char line[512];
			while (fgets(line, sizeof line, sf) && n_sec < 32) {
				size_t l = strlen(line);
				while (l && (line[l - 1] == '\n' || line[l - 1] == '\r')) line[--l] = '\0';
				char *k, *v;
				if (!kv(line, &k, &v)) continue;
				sec_k[n_sec] = strdup(k);
				sec_v[n_sec] = strdup(v);
				if (sec_k[n_sec] && sec_v[n_sec]) n_sec++;
				else { free(sec_k[n_sec]); free(sec_v[n_sec]); }
			}
			fclose(sf);
		}
	}

	if (!kind || (strcmp(kind, "install") && strcmp(kind, "oobe"))) {
		fprintf(stderr, "peacock-oobe: --kind install|oobe required\n");
		return 2;
	}
	if (!local && (!base || !pubkey)) {
		fprintf(stderr, "peacock-oobe: need --local <dir> or --base <url> --pubkey <file>\n");
		return 2;
	}

	const char *fname = !strcmp(kind, "install") ? "install.toml" : "configure.toml";
	char toml_path[600], scripts_dir[600], err[256];

	if (local) {
		snprintf(toml_path, sizeof toml_path, "%s/%s", local, fname);
		snprintf(scripts_dir, sizeof scripts_dir, "%s", local);
	} else {
		mkdir(WORKDIR, 0700);
		char url[700];
		snprintf(url, sizeof url, "%s/%s", base, fname);
		snprintf(toml_path, sizeof toml_path, "%s/%s", WORKDIR, fname);
		if (!cached_verified(toml_path, pubkey, err, sizeof err) &&
		    bp_fetch_verify(url, pubkey, toml_path, err, sizeof err) != 0) {
			printf("ERROR fetch %s: %s\n", fname, err);
			return 1;
		}
		snprintf(scripts_dir, sizeof scripts_dir, "%s", WORKDIR);
	}

	bp_blueprint *bp = bp_load(toml_path, err, sizeof err);
	if (!bp) {
		printf("ERROR load %s: %s\n", fname, err);
		return 1;
	}

	/* Shared desktop/login catalog: configure.toml binds its desktop/dm fields to a signed
	 * catalog published beside the flavor directory. Fetch + bind it before seeding defaults or
	 * checking answers so the option lists (and their capability gates) are populated. */
	if (bp->catalog_file) {
		char cat_path[700];
		if (local) {
			if (bp_catalog_local_path(local, bp->catalog_file, cat_path, sizeof cat_path) != 0) {
				printf("ERROR catalog path too long\n");
				bp_free(bp);
				return 1;
			}
		} else {
			char cat_url[800];
			const char *bn = strrchr(bp->catalog_file, '/');
			bn = bn ? bn + 1 : bp->catalog_file;
			snprintf(cat_path, sizeof cat_path, "%s/%s", WORKDIR, bn);
			if (bp_catalog_url(base, bp->catalog_file, cat_url, sizeof cat_url) != 0) {
				printf("ERROR catalog URL too long\n");
				bp_free(bp);
				return 1;
			}
			if (!cached_verified(cat_path, pubkey, err, sizeof err) &&
			    bp_fetch_verify(cat_url, pubkey, cat_path, err, sizeof err) != 0) {
				printf("ERROR fetch catalog: %s\n", err);
				bp_free(bp);
				return 1;
			}
		}
		if (bp_bind_catalog(bp, cat_path, err, sizeof err) != 0) {
			printf("ERROR catalog: %s\n", err);
			bp_free(bp);
			return 1;
		}
	}

	bp_answers *a = bp_answers_load(answers_file ? answers_file : "");
	for (size_t i = 0; i < n_set; i++) bp_answers_set(a, set_k[i], set_v[i]);
	seed_defaults(bp, a);
	/* The builder and `--set` pass lowercase ids ("xfce", "plasma", "sddm"); store the catalog
	 * label so the capability gate and the desktop/login env export see the UI's value. */
	bp_canonicalize_catalog_answers(bp, a);

	/* Capability probes run at load time. Export them for the stage scripts and reject a
	 * captured/--set answer that selects a gated option on hardware that cannot run it. */
	bp_capability_env(bp);
	char caperr[256];
	if (bp_answers_check_capabilities(bp, a, caperr, sizeof caperr) != 0) {
		printf("ERROR %s\n", caperr);
		bp_answers_free(a);
		bp_free(bp);
		return 1;
	}

	/* Expose the (signed-blueprint, therefore trusted) flavor archive + digest so fetch-base.sh can
	 * verify the download. The child sh inherits our environment. */
	if (bp->archive_url) {
		char *u = bp_expand(bp->archive_url, a);
		setenv("BP_ARCHIVE_URL", u ? u : bp->archive_url, 1);
		free(u);
		setenv("BP_ARCHIVE_SHA256", bp->archive_sha256 ? bp->archive_sha256 : "", 1);
	}

	/* Native repo config from the signed [native] table. The stage script uses these to add the
	 * flavor's package-manager repo + key; the key digest is trusted because the TOML is signed. */
	if (bp->native_repo_base)
		setenv("BP_NATIVE_REPO_BASE", bp->native_repo_base, 1);
	if (bp->native_channel)
		setenv("BP_NATIVE_CHANNEL", bp->native_channel, 1);
	if (bp->native_key_name)
		setenv("BP_NATIVE_KEY_NAME", bp->native_key_name, 1);
	if (bp->native_key_sha256)
		setenv("BP_NATIVE_KEY_SHA256", bp->native_key_sha256, 1);

	bp_phase phase = !strcmp(kind, "install") ? BP_PHASE_INSTALL : BP_PHASE_OOBE;
	const bp_stage **ord = malloc(sizeof(*ord) * (bp->n_stages ? bp->n_stages : 1));
	size_t n = bp_phase_order(bp, phase, ord);

	int rc = 0;
	for (size_t s = 0; s < n; s++) {
		const bp_stage *st = ord[s];
		if (!bp_when_eval(st->when, a)) {
			bp_set_stage_status(a, st->id, "skipped");
			if (answers_file) bp_answers_save(a, answers_file);
			continue;
		}
		/* A stage that succeeded in an earlier apply is already reflected in the target. Skip it on
		 * retry so a failure late in the blueprint does not redo account/hostname/etc. (The wizard
		 * marks a stage pending again if the user actually changes one of its answers.) */
		const char *st_status = bp_stage_status(a, st->id);
		if (st_status && !strcmp(st_status, "done")) {
			if (!st->hidden) printf("STEP %s\n", st->title ? st->title : st->id);
			printf("LOG already applied; skipping\n");
			fflush(stdout);
			continue;
		}
		const char *miss = missing_required(st, a, sec_k, sec_v, n_sec);
		if (miss) {
			printf("ERROR stage %s: missing required answer %s\n", st->id, miss);
			bp_set_stage_status(a, st->id, "pending"); /* resumable */
			if (answers_file) bp_answers_save(a, answers_file);
			rc = 1;
			break;
		}
		/* Hidden stages are implementation details (repo setup, autologin): run them, but keep
		 * them out of the progress UI's step list. */
		if (!st->hidden) {
			printf("STEP %s\n", st->title ? st->title : st->id);
			if (st->description) printf("LOG %s\n", st->description);
		}
		fflush(stdout);

		/* fetch + verify the step's script before running it */
		if (!local && st->action_script) {
			char surl[800], spath[800], serr[256];
			snprintf(surl, sizeof surl, "%s/%s", base, st->action_script);
			snprintf(spath, sizeof spath, "%s/%s", WORKDIR, st->action_script);
			if (!cached_verified(spath, pubkey, serr, sizeof serr) &&
			    bp_fetch_verify(surl, pubkey, spath, serr, sizeof serr) != 0) {
				printf("ERROR fetch script %s: %s\n", st->action_script, serr);
				bp_set_stage_status(a, st->id, "pending"); /* resumable */
				if (answers_file) bp_answers_save(a, answers_file);
				rc = 1;
				break;
			}
		}

		if (bp_run_stage_action(bp, st, a, root, scripts_dir, sec_k, sec_v, n_sec, 1) != 0) {
			printf("ERROR stage %s failed\n", st->id);
			bp_set_stage_status(a, st->id, "pending"); /* resumable */
			if (answers_file) bp_answers_save(a, answers_file);
			rc = 1;
			break;
		}
		bp_set_stage_status(a, st->id, "done");
		/* Persist immediately: a later stage failing (or the device losing power) must not throw
		 * away the fact that this one already ran. */
		if (answers_file) bp_answers_save(a, answers_file);
	}

	if (rc == 0) {
		if (phase == BP_PHASE_OOBE) a->oobe_done = 1;
		else a->install_done = 1;
		if (answers_file) bp_answers_save(a, answers_file);
		printf("DONE\n");
	}
	fflush(stdout);

	free(ord);
	bp_answers_free(a);
	bp_free(bp);
	return rc;
}
