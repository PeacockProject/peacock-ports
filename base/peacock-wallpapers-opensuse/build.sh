# shellcheck shell=sh
package() {
    set -e
    share="$pkgdir$FLAVOR_DATADIR"
    for variant in primary alternate; do
        case "$variant" in
            primary)   prefix=; wp="$share/wallpapers/PeacockOpenSUSE" ;;
            alternate) prefix=alt-; wp="$share/wallpapers/PeacockOpenSUSEAlt" ;;
        esac
        install -d "$wp/contents/images"
        for size in 1080x2280 2560x1440; do
            src="$prefix$size.svg"
            install -Dm644 "$src" "$share/backgrounds/peacock-opensuse/$src"
            rsvg-convert -o "$wp/contents/images/$size.png" "$src"
        done
        install -m644 "${prefix}metadata.json" "$wp/metadata.json"
    done
    install -Dm644 wallpapers.xml "$share/gnome-background-properties/peacock-opensuse.xml"
    install -Dm644 ARTWORK.md "$share/doc/peacock-wallpapers-opensuse/ARTWORK.md"
    install -Dm755 apply-wallpaper "$pkgdir$FLAVOR_BINDIR/peacock-opensuse-wallpaper"
    install -Dm644 peacock-opensuse.desktop "$pkgdir$FLAVOR_SYSCONFDIR/xdg/autostart/peacock-opensuse.desktop"
    install -Dm644 90_peacock-opensuse.gschema.override "$share/glib-2.0/schemas/90_peacock-opensuse.gschema.override"
}
