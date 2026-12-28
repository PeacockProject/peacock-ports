# shellcheck shell=sh
package() {
    set -e
    share="$pkgdir$FLAVOR_DATADIR"
    wp="$share/wallpapers/PeacockKali"
    install -d "$wp/contents/images"
    for size in 1080x2280 2560x1440; do
        install -Dm644 "$size.svg" "$share/backgrounds/peacock-kali/$size.svg"
        rsvg-convert -o "$wp/contents/images/$size.png" "$size.svg"
    done
    install -m644 metadata.json "$wp/"
    install -Dm644 ARTWORK.md "$share/doc/peacock-wallpapers-kali/ARTWORK.md"
    install -Dm755 apply-wallpaper "$pkgdir$FLAVOR_BINDIR/peacock-kali-wallpaper"
    install -Dm644 peacock-kali.desktop "$pkgdir$FLAVOR_SYSCONFDIR/xdg/autostart/peacock-kali.desktop"
    install -Dm644 90_peacock-kali.gschema.override "$share/glib-2.0/schemas/90_peacock-kali.gschema.override"
}
