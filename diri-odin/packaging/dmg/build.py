"""dmgbuild, for a Mac where another program holds every new disk: a stuck simulator service
refuses each eject ("Simulators are still shutting down") until the Mac restarts. By the time
dmgbuild ejects its image it has written everything to it, so after a few refusals it is forced.

  uvx --from dmgbuild==2.0.0 python packaging/dmg/build.py <dmgbuild's arguments>
"""
import sys

from dmgbuild import __main__ as cli, core

REFUSALS = 4  # about 8 s
eject = core.eject
refused = {}


def patient_eject(device, force=False):
    ret, output = eject(device, force=force)
    if ret and not force:
        refused[device] = refused.get(device, 0) + 1
        if refused[device] >= REFUSALS:
            print(f"==> {device} is still held by another program; ejecting it anyway", file=sys.stderr)
            ret, output = eject(device, force=True)
    return ret, output


core.eject = patient_eject
if __name__ == "__main__":
    cli.main()
