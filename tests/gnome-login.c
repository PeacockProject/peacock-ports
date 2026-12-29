// Exercise the actual OOBE catalog bindings and conditional dropdowns.
#include "blueprint.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
    char error[512];
    for (int i = 1; i < argc; i++) {
        bp_blueprint *bp = bp_load(argv[i], error, sizeof error);
        assert(bp && bp_bind_catalog(bp, "blueprints/catalog/desktops.toml", error, sizeof error) == 0);
        bp_answers *answers = bp_answers_load("/dev/null");
        for (size_t j = 0; j <= bp->catalog->n_desktops; j++) {
            const bp_catalog_entry *de = j ? &bp->catalog->desktops[j-1] : NULL;
            int gnome = de && (!strcmp(de->id, "gnome") || !strcmp(de->id, "gnome-mobile"));
            bp_answers_set(answers, "desktop", de ? de->label : "none");
            int shown = 0;
            for (size_t s = 0; s < bp->n_stages; s++) {
                const bp_stage *stage = &bp->stages[s];
                for (size_t k = 0; k < stage->n_fields; k++) {
                    const bp_field *f = &stage->fields[k];
                    if (!f->key || strcmp(f->key, "dm") || !bp_when_eval(f->when, answers)) continue;
                    shown++;
                    assert(f->type == BP_FIELD_DROPDOWN);
                    if (gnome) {
                        assert(!strcmp(f->options, "GDM") && !strcmp(f->def, "GDM"));
                        bp_answers_set(answers, "dm", f->def);
                        bp_catalog_selection_env(bp, answers);
                        assert(!strcmp(getenv("BP_DM_ID"), "gdm") && *getenv("BP_DM_PACKAGES"));
                    } else {
                        assert(strstr(f->options, "SDDM") && strstr(f->options, "LightDM"));
                    }
                }
            }
            assert(shown == (de != NULL));
        }
        bp_answers_free(answers);
        bp_free(bp);
    }
}
