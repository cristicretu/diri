# dmgbuild settings for the first-install DMG (scripts/package_beta.sh).
#   -D app=<path to the signed .app>  -D here=packaging/dmg
# Icon centres match DIRI and APPS in background.html: Diri in the ribbon's bowl, Applications at its end.
import os.path

app = defines["app"]  # noqa: F821 (dmgbuild provides defines)
name = os.path.basename(app)
here = defines["here"]  # noqa: F821

format = "UDZO"
files = [app]
symlinks = {"Applications": "/Applications"}
# Setting the extension flag adds FinderInfo to the signed application.
hide_extensions = []

background = os.path.join(here, "background.png")  # background@2x.png is picked up beside it
window_rect = ((200, 120), (700, 432))  # with the title bar, 32 on macOS 26 and later
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
icon_size = 128
text_size = 12
arrange_by = None
icon_locations = {name: (200, 205), "Applications": (570, 244)}
