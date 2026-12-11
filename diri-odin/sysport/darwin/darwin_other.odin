#+build !darwin
package sysport_darwin

PID_Info_Flavor :: enum i32 {
	BSDINFO       = 3,
	VNODEPATHINFO = 9,
}

// The fields src/ uses, under the names macOS gives them. pbi_status: 4 = stopped, 5 = zombie.
proc_bsdinfo :: struct {
	pbi_status:       u32,
	pbi_pid:          u32,
	pbi_ppid:         u32,
	pbi_uid:          u32,
	pbi_comm:         [16]byte,
	pbi_name:         [32]byte,
	pbi_pgid:         u32,
	e_tdev:           u32,
	e_tpgid:          u32,
	pbi_start_tvsec:  u64,
	pbi_start_tvusec: u64,
}

proc_vnodepathinfo :: struct {
	pvi_cdir: struct {
		vip_path: [4096]byte,
	},
}
