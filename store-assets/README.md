# Mosh Terminal store assets

`screenshots/` holds App Store screenshots of the real app in a live session, without alpha, in the sizes App Store Connect accepts:

| Folder | Display | Size |
|---|---|---|
| `iphone-6.9` | iPhone large (iPhone 18 Pro Max) | 1320 x 2868 |
| `iphone-6.3` | iPhone medium (iPhone 18 Pro) | 1206 x 2622 |
| `duo-outer` | iPhone Duo, folded | 1398 x 2034 |
| `duo-inner` | iPhone Duo, unfolded | 2853 x 2007 |
| `ipad-13` | iPad 13-inch | 2064 x 2752 |

| File | Shows |
|---|---|
| `01-editor` | vim on a remote host |
| `02-shell` | the shell with the keyboard and terminal keys |
| `03-hosts` | the host list (phone-width displays only) |
| `04-htop` | htop |

Suggested order is the file order.

## Retaking them

1. Run a Linux container or VM with SSH, mosh, tmux, vim, git and htop, and a user `dev`. Run `source/demo.sh` in it as `dev` to create the sample project and prompt.
2. Add it in the app as the host "Studio" and connect once.
3. Set a clean status bar: `xcrun simctl status_bar <device> override --time 9:41 --batteryState charged --batteryLevel 100`.
4. Open each scene and capture it with `xcrun simctl io <device> screenshot <file>.png`. On a Duo add `--display=LCD` (folded) or `--display=LCD-1` (unfolded).
5. Flatten the PNGs to RGB.

All hosts in the shots are made up.
