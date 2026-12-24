# path_slack.tcl: run by path_slack.sh inside OpenSTA. Loads a finished run the way the flow's own post-layout timing
# step does, then prints the worst slack per endpoint class.
# env: STA_RUN (run directory), STA_CORNER, STA_SPEF (extracted wires)
set corner $::env(STA_CORNER)
set step [glob $::env(STA_RUN)/*-openroad-stapostpnr]
set ::env(SCRIPTS_DIR) [lindex [glob /nix/store/*/lib/python3*/site-packages/librelane/scripts] 0]
set ::env(_TCL_ENV_IN) [glob $step/$corner/_env*.tcl]
set ::env(_CURRENT_CORNER_NAME) $corner
set ::env(_CURRENT_CORNER_NETLISTS) {}
set ::env(_CURRENT_SPEF_BY_CORNER) $::env(STA_SPEF)
set libs {}
set f [open $step/$corner/sta.log r]
while {[gets $f line] >= 0} {
    if {[regexp {Reading cell library for the .* corner at '(.*)'} $line -> path]} { lappend libs $path }
    if {[regexp {Reading design constraints file at '(.*)'} $line -> path]} { set ::env(_SDC_IN) $path }
}
close $f
set ::env(_CURRENT_CORNER_LIBS) $libs
source $::env(SCRIPTS_DIR)/openroad/common/io.tcl
set_cmd_units -time ns -capacitance pF -current mA -voltage V -resistance kOhm -distance um
read_timing_info
read_spefs
foreach {name sta_corner} [lln::get_corner_dict] { lln::set_sta_cmd_corner $name; break }

# setup: the worst path of every endpoint with less than 8 ns of slack, grouped by the cell type at its end
array set worst {}
array set count {}
foreach p [find_timing_paths -path_delay max -sort_by_slack -unique_paths_to_endpoint -group_path_count 200000 -slack_max 8.0] {
    set ref port
    catch { set ref [get_property [get_cells -of_objects [get_property $p endpoint]] ref_name] }
    set slack [get_property $p slack]
    if {![info exists worst($ref)]} { set worst($ref) $slack; set count($ref) 0 }
    if {$slack < $worst($ref)} { set worst($ref) $slack }
    incr count($ref)
}
foreach ref [lsort [array names worst]] {
    puts [format "SETUP ends at %-36s worst %+.3f ns (%d endpoints under 8 ns)" $ref $worst($ref) $count($ref)]
}

# hold: the whole chip, then only the paths through the write-data delay cells
puts [format "HOLD  all paths %42s %+.3f ns" worst [worst_slack -min]]
set pins [get_pins -hierarchical *u_wdr_dly*/X]
set hold ""
foreach pin $pins {
    foreach p [find_timing_paths -through $pin -path_delay min -sort_by_slack -group_path_count 1] {
        set slack [get_property $p slack]
        if {$hold eq "" || $slack < $hold} { set hold $slack }
    }
}
if {$hold ne ""} {
    puts [format "HOLD  through %3d write-data delay cells %17s %+.3f ns" [llength $pins] worst $hold]
}
puts "DONE"
exit
