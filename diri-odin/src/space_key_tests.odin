#+build darwin
package diri

import "core:sync"
import "core:testing"

// macOS says it handled a Space and types nothing. With a keyboard layout Diri types it; an input method
// (Pinyin) and a composition have their own use for the key.
@(test)
test_swallowed_space_is_typed :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // makes a view
	defer sync.mutex_unlock(&g_dterm_test_mu)
	US, PINYIN :: "com.apple.keylayout.US", "com.apple.inputmethod.SCIM.ITABC"
	SPACE, A :: 49, 0
	testing.expect_value(t, diri_os_test_swallowed_key(SPACE, " ", US, ""), 1)
	testing.expect_value(t, diri_os_test_swallowed_key(SPACE, " ", "org.sil.ukelele.keylayout.mine", ""), 1)
	testing.expect_value(t, diri_os_test_swallowed_key(SPACE, " ", PINYIN, ""), 0)
	testing.expect_value(t, diri_os_test_swallowed_key(SPACE, " ", US, "´"), 0)
	testing.expect_value(t, diri_os_test_swallowed_key(A, "a", US, ""), 0) // a held letter's accent menu
}
