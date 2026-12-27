#!/usr/bin/env python3
"""Bluetooth Settings without BlueZ, which comes later and goes again."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from bluetooth import start_fake
from ipc_client import IPCClient, spawn_compositor, stop_process
from power_profiles import wait_for
from ui_driver import UIDriver

MISSING = 'The Bluetooth service is not running'


def main():
    fake = None
    bus = os.environ['DBUS_SESSION_BUS_ADDRESS']
    with tempfile.TemporaryDirectory(prefix='rediwm-bluez-') as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp, renderer=os.environ.get('REDIWM_TEST_RENDERER', 'gles2'),
                                        config_content='[compositor]\nxwayland = false\n', env_extra={
            'DBUS_SYSTEM_BUS_ADDRESS': bus, 'DBUS_SESSION_BUS_ADDRESS': '', 'XDG_CACHE_HOME': str(tmp),
            'PIPEWIRE_RUNTIME_DIR': str(tmp), 'PULSE_SERVER': 'unix:/nonexistent-rediwm-test-pulse'})
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ui = UIDriver(ipc)
                widgets = lambda: ui.widgets('control_center')
                shown = lambda label: any(w.get('label') == label for w in widgets())
                switch = lambda: any(w['name'] == 'bluetooth_enabled' for w in widgets())
                ipc.open_control_center()
                ui.wait_settled('control_center')
                ui.click(ui.scroll_into_view('bluetooth', panel='control_center'), panel='control_center')
                wait_for(lambda: shown(MISSING), 'missing service')
                assert not switch(), 'a switch that cannot do anything'
                # The page is open the whole time, and hears of each change.
                fake = start_fake()
                wait_for(lambda: shown('WH-1000XM5') and switch() and not shown(MISSING), 'late service')
                fake.terminate()
                fake.wait(timeout=5)
                wait_for(lambda: shown(MISSING) and not switch(), 'service gone')
        finally:
            if fake and fake.poll() is None:
                fake.kill()
            stop_process(process)
            log.close()
    print('PASS: missing BlueZ is explained, and the page follows a service that comes and goes')


if __name__ == '__main__':
    if '--private' not in sys.argv:
        raise SystemExit(subprocess.call(['dbus-run-session', '--', sys.executable, __file__, '--private']))
    main()
