// The updater's state and the two objects Sparkle talks to (sparkle_bridge.m), for the app and tests.
#pragma once
#import <Foundation/Foundation.h>

// Same order as Updater_Status in updater.odin.
typedef enum {
    DIRI_UPDATE_IDLE = 0,
    DIRI_UPDATE_CHECKING,
    DIRI_UPDATE_UP_TO_DATE,
    DIRI_UPDATE_AVAILABLE,      // needs the person first: "Install"
    DIRI_UPDATE_CHECK_FAILED,
    DIRI_UPDATE_DOWNLOADING,
    DIRI_UPDATE_INSTALLING,     // after "Install", up to the password and the unpacking
    DIRI_UPDATE_READY,          // staged: installs on quit, or now with a restart
    DIRI_UPDATE_ON_QUIT,        // staged after "Install": installs on quit only
    DIRI_UPDATE_INSTALL_FAILED,
    DIRI_UPDATE_MOVE_APP,       // running from a disk image or the downloads quarantine
    DIRI_UPDATE_OLD_MACOS,
    DIRI_UPDATE_REOPEN, // the app was replaced while it ran: macOS lets it install nothing
} DiriUpdateState;

@interface DiriSparkleDelegate : NSObject
@end
@interface DiriUpdateDriver : NSObject
@end

void diri_updater_adopt(id updater, id delegate, id driver);
void diri_os_updater_check_for_updates(void);
bool diri_os_updater_auto_checks(void);
bool diri_os_updater_check_in_background(void);
void diri_os_updater_install_available(void);
int32_t diri_os_updater_state(char *out_buf, int32_t cap);
int32_t diri_os_updater_staged(char *out_buf, int32_t cap);
void diri_os_request_render(void);
void diri_os_open_url(const char *url);
