# shellcheck shell=sh
package() {
    set -e
    share="$pkgdir$FLAVOR_DATADIR"
    for variant in primary alternate; do
        case "$variant" in
            primary)   prefix=; wp="$share/wallpapers/PeacockDebian" ;;
            alternate) prefix=alt-; wp="$share/wallpapers/PeacockDebianAlt" ;;
        esac
        install -d "$wp/contents/images"
        for size in 1080x2280 2560x1440; do
            src="$prefix$size.svg"
            install -Dm644 "$src" "$share/backgrounds/peacock-debian/$src"
            rsvg-convert -o "$wp/contents/images/$size.png" "$src"
        done
        install -m644 "${prefix}metadata.json" "$wp/metadata.json"
    done
    install -Dm644 wallpapers.xml "$share/gnome-background-properties/peacock-debian.xml"
    install -Dm644 ARTWORK.md "$share/doc/peacock-wallpapers-debian/ARTWORK.md"
    install -Dm755 apply-wallpaper "$pkgdir$FLAVOR_BINDIR/peacock-debian-wallpaper"
    install -Dm644 peacock-debian.desktop "$pkgdir$FLAVOR_SYSCONFDIR/xdg/autostart/peacock-debian.desktop"
    install -Dm644 90_peacock-debian.gschema.override "$share/glib-2.0/schemas/90_peacock-debian.gschema.override"
}
