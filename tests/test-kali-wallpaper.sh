#!/bin/sh
# Run with KDE Frameworks 6 config tools, without touching a real Plasma session.
set -eu
script=$(dirname "$0")/../base/peacock-wallpapers-kali/apply-wallpaper
tmp=$(mktemp -d)
trap 'rm -r "$tmp"' EXIT
export HOME="$tmp" XDG_CONFIG_HOME="$tmp/config" XDG_CONFIG_DIRS="$tmp/etc"
export XDG_STATE_HOME="$tmp/state" PATH="$tmp:$PATH"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CONFIG_DIRS" "$XDG_STATE_HOME/peacock"
printf '%s\n' '#!/bin/sh' 'echo "$1" >> "$HOME/applied"' > "$tmp/plasma-apply-wallpaperimage"
chmod +x "$tmp/plasma-apply-wallpaperimage"
lock="$XDG_CONFIG_HOME/kscreenlockerrc"
marker="$XDG_STATE_HOME/peacock/kali-lockscreen"
set -- --file kscreenlockerrc --group Greeter --group Wallpaper --group org.kde.image --group General --key Image

# Upgrade from 1.0.0, where only the home screen was handled.
touch "$XDG_STATE_HOME/peacock/kali-wallpaper"
printf '[Daemon]\nAutolock=false\n' > "$lock"
sh "$script"
[ "$(kreadconfig6 "$@")" = file:///usr/share/wallpapers/PeacockKali/ ]
grep -qx Autolock=false "$lock"
[ ! -e "$tmp/applied" ]

# Resetting the lock image after first login must stick.
kwriteconfig6 "$@" --delete ''
sh "$script"
[ -z "$(kreadconfig6 "$@")" ]

# An existing lock image or alternate plugin must survive first login.
rm "$marker" "$XDG_STATE_HOME/peacock/kali-wallpaper"
kwriteconfig6 "$@" file:///custom.png
sh "$script"
[ "$(kreadconfig6 "$@")" = file:///custom.png ]
[ "$(cat "$tmp/applied")" = /usr/share/wallpapers/PeacockKali ]
rm "$marker"
printf '[Greeter]\nWallpaperPlugin=org.kde.slideshow\n' > "$lock"
sh "$script"
[ -z "$(kreadconfig6 "$@")" ]
