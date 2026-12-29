# EdgePilot — macOS edge gesture utility

Native macOS gesture experiments for Apple Silicon Macs. Edge gestures drive volume, brightness, media and keyboard shortcuts, with local visual feedback. The original scripts contain the Objective-C/C source and CLI and build on the Mac using Apple Command Line Tools.

## Source versions
- `Install_EdgePilot.sh`: original local install.
- `Repair_EdgePilot.sh`: native service repair (1.1).
- `Update_EdgePilot_HUD.sh`: visual feedback update (1.2).
- `EdgePilot_Native_Animation.sh`: original media-key mode (1.3).

Review the scripts, then run the installer or matching upgrade in Terminal. Do not run unrelated repair steps automatically. macOS Accessibility permission is granted by the user in System Settings. The local background service can be managed with `edgepilot status`, `edgepilot restart` and its documented CLI options. Some gestures and OS-native visual indicators may depend on the hardware and OS permissions; native background behavior has not been independently retested here.

Original source: All Rights Reserved. Third-party and platform rights are unaffected.
