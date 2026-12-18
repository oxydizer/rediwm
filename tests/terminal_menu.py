"""Drive RediTerm's titlebar menu across the compositor and client trees."""
from ui_driver import UIDriver


def open_titlebar_menu(ipc, window):
    ui = UIDriver(ipc)
    panel = f"window/{window}"
    ui.panel_click(panel, f"{panel}/tab_leading")
    ipc.wait_for_frame()
    return ui


def click_titlebar_option(ipc, window, action):
    ui = open_titlebar_menu(ipc, window)
    # Hover opens the side submenu. The click also opens its compact variant,
    # which replaces the main menu and does not open on hover.
    ui.client_click(window, {"menu": "options"})
    ipc.wait_for_frame()
    ui.client_click(window, {"menu": action})
