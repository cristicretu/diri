package diri

import "core:encoding/json"
import "core:reflect"
import "core:strings"
import "core:testing"

// Every switch and choice can be put back. The daemon keeps what a save leaves out, so a setting that
// is only written when it is on comes back at the next start: the skin did, in 2.0.20 and 2.0.21.
@(test)
test_every_setting_can_be_put_back :: proc(t: ^testing.T) {
	saved: Store_Prefs // what the daemon has
	want:  Store_Prefs // what the app shows
	defer {
		delete(saved.default_model)
		delete(saved.skin_plugin)
	}
	save :: proc(want, saved: ^Store_Prefs) {
		sb := strings.builder_make(context.temp_allocator)
		json_write_prefs(&sb, want)
		v, _ := json.parse(sb.buf[:], allocator = context.temp_allocator)
		store_prefs_from_json(v.(json.Object), saved)
	}
	want.notify_quiet = {true, 0, 90}
	save(&want, &saved)
	testing.expect_value(t, saved.notify_quiet, want.notify_quiet)
	want.notify_quiet = QUIET_DEFAULT
	save(&want, &saved)
	testing.expect_value(t, saved.notify_quiet, QUIET_DEFAULT)
	n := 0
	for f in reflect.struct_fields_zipped(Store_Prefs) {
		b := reflect.struct_field_value(want, f)
		at := ([^]u8)(b.data)
		size := reflect.size_of_typeid(f.type.id)
		is_bool := reflect.is_boolean(f.type)
		if !is_bool && !reflect.is_enum(f.type) do continue
		if f.name == "skin" do at[0] = u8(Skin_Id.Blades_05) // Plugin needs the plugin's name
		else do at[0] = 1
		save(&want, &saved)
		now := ([^]u8)(&saved)[f.offset:]
		testing.expectf(t, now[0] == at[0], "%s isn't saved when it is changed", f.name)
		for i in 0 ..< size do at[i] = 0
		save(&want, &saved)
		testing.expectf(t, now[0] == 0, "%s isn't saved when it is put back", f.name)
		n += 1
	}
	testing.expect(t, n >= 20, "the settings were looked at")
}
