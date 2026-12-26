# Copyright 2025 LibreLane Contributors
#
# Adapted from OpenLane
#
# Copyright 2020-2022 Efabless Corporation
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# GPIHost power grid for a design with one SRAM hard macro, RM_IHPSG13_1P_256x32_c2_bm_bist.
#
# Base: LibreLane 3.1.0.dev4, scripts/openroad/common/pdn_cfg.tcl, kept as it is up to the
# point where it defines the grid for macros. Two changes were made to it:
#   1. The stock macro grid (the last statements of the stock file) is not used.
#   2. A section at the bottom of this file, "GPIHost: macro supply through full-height
#      stripes", takes its place.
# The licence header above belongs to LibreLane and stays. The new section is GPIHost's own
# work, SPDX-License-Identifier: Apache-2.0.
#
# Why the stock macro grid does not work here. It ties a macro to the core grid with a connection
# between the vertical stripe layer (Metal4) and the horizontal one (TopMetal1). A Tiny Tapeout
# design runs with FP_PDN_MULTILAYER 0, so no TopMetal1 stripe exists, there is nothing to tie to,
# and pdngen fails with PDN-0232 (grid "macro - sram0" has no shapes) followed by PDN-0233. This was
# observed on this host, with this design and the stock file.
#
# The idea instead. The supply pins of the macro are Metal4 columns: the same layer as the core
# grid's vertical stripes. According to the macro's LEF, VSS! columns run over the full height;
# VDD! columns stop 38.825 um above the macro's lower edge and VDDARRAY! columns start 45.465 um
# above it; four more VDD! columns run the full height. Each column is 2.81 um across, and the
# columns repeat every 11.24 um. If the core grid's stripes are drawn right on top of the
# columns, same layer and same net, each stripe touches the macro by overlap and no extra wire is
# needed. The stripe numbers come from the FP_PDN_V* keys of src/config.json: pitch 67.44
# (6 x 11.24), width 2.1, spacing 3.52 (so that a VPWR and a VGND stripe are 5.62 um apart, half
# a column pitch), offset 40.2. Nothing below depends on a macro's name or its place.
#
# What has to be arranged, and what has to be proved:
#   - pdngen treats a fixed macro as an obstacle and ends its stripes short of it. So the macro
#     is marked "placed" only while the stripes are built, and has its old status back before
#     anything reaches the database (see gpih_hold_macros_free).
#   - After the stripes are in the database, each stripe laid over a macro is compared with
#     the macro's supply rectangles, and each supply pin of the macro must be touched by a
#     stripe (see gpih_verify_macro_supply). A failure prints lines that start with
#     "GPIHPDN BAD" and ends the step with an error.
# No stripe is aligned to the routing tracks. The Metal4 track pitch is 0.48 um (tech LEF) and
# does not divide 11.24 um, so such an alignment would shift stripes off their columns.

source $::env(SCRIPTS_DIR)/openroad/common/io.tcl
source $::env(SCRIPTS_DIR)/openroad/common/set_global_connections.tcl
set_global_connections

set secondary []
foreach vdd $::env(VDD_NETS) gnd $::env(GND_NETS) {
    if { $vdd != $::env(VDD_NET)} {
        lappend secondary $vdd

        set db_net [[ord::get_db_block] findNet $vdd]
        if {$db_net == "NULL"} {
            set net [odb::dbNet_create [ord::get_db_block] $vdd]
            $net setSpecial
            $net setSigType "POWER"
        }
    }

    if { $gnd != $::env(GND_NET)} {
        lappend secondary $gnd

        set db_net [[ord::get_db_block] findNet $gnd]
        if {$db_net == "NULL"} {
            set net [odb::dbNet_create [ord::get_db_block] $gnd]
            $net setSpecial
            $net setSigType "GROUND"
        }
    }
}

set_voltage_domain -name CORE -power $::env(VDD_NET) -ground $::env(GND_NET) \
    -secondary_power $secondary



if { $::env(PDN_MULTILAYER) == 1 } {

    set arg_list [list]
    if { $::env(PDN_ENABLE_PINS) } {
        lappend arg_list -pins "$::env(PDN_VERTICAL_LAYER) $::env(PDN_HORIZONTAL_LAYER)"
    }

    define_pdn_grid \
        -name stdcell_grid \
        -starts_with POWER \
        -voltage_domain CORE \
        {*}$arg_list

    set arg_list [list]
    append_if_equals arg_list PDN_EXTEND_TO "core_ring" -extend_to_core_ring
    append_if_equals arg_list PDN_EXTEND_TO "boundary" -extend_to_boundary

    add_pdn_stripe \
        -grid stdcell_grid \
        -layer $::env(PDN_VERTICAL_LAYER) \
        -width $::env(PDN_VWIDTH) \
        -pitch $::env(PDN_VPITCH) \
        -offset $::env(PDN_VOFFSET) \
        -spacing $::env(PDN_VSPACING) \
        -starts_with POWER \
        {*}$arg_list

    add_pdn_stripe \
        -grid stdcell_grid \
        -layer $::env(PDN_HORIZONTAL_LAYER) \
        -width $::env(PDN_HWIDTH) \
        -pitch $::env(PDN_HPITCH) \
        -offset $::env(PDN_HOFFSET) \
        -spacing $::env(PDN_HSPACING) \
        -starts_with POWER \
        {*}$arg_list

    add_pdn_connect \
        -grid stdcell_grid \
        -layers "$::env(PDN_VERTICAL_LAYER) $::env(PDN_HORIZONTAL_LAYER)"
} else {

    set arg_list [list]
    if { $::env(PDN_ENABLE_PINS) } {
        lappend arg_list -pins "$::env(PDN_VERTICAL_LAYER)"
    }

    define_pdn_grid \
        -name stdcell_grid \
        -starts_with POWER \
        -voltage_domain CORE \
        {*}$arg_list

    set arg_list [list]
    append_if_equals arg_list PDN_EXTEND_TO "core_ring" -extend_to_core_ring
    append_if_equals arg_list PDN_EXTEND_TO "boundary" -extend_to_boundary

    add_pdn_stripe \
        -grid stdcell_grid \
        -layer $::env(PDN_VERTICAL_LAYER) \
        -width $::env(PDN_VWIDTH) \
        -pitch $::env(PDN_VPITCH) \
        -offset $::env(PDN_VOFFSET) \
        -spacing $::env(PDN_VSPACING) \
        -starts_with POWER \
        {*}$arg_list
}

# Adds the standard cell rails if enabled.
if { $::env(PDN_ENABLE_RAILS) == 1 } {
    add_pdn_stripe \
        -grid stdcell_grid \
        -layer $::env(PDN_RAIL_LAYER) \
        -width $::env(PDN_RAIL_WIDTH) \
        -followpins

    add_pdn_connect \
        -grid stdcell_grid \
        -layers "$::env(PDN_RAIL_LAYER) $::env(PDN_VERTICAL_LAYER)"
}


# Adds the core ring if enabled.
if { $::env(PDN_CORE_RING) == 1 } {
    if { $::env(PDN_MULTILAYER) == 1 } {
        set arg_list [list]
        append_if_flag arg_list PDN_CORE_RING_ALLOW_OUT_OF_DIE -allow_out_of_die
        append_if_flag arg_list PDN_CORE_RING_CONNECT_TO_PADS -connect_to_pads
        append_if_equals arg_list PDN_EXTEND_TO "boundary" -extend_to_boundary
        append_if_exists_argument arg_list PDN_CORE_RING_CONNECT_TO_PAD_LAYERS -connect_to_pad_layers

        set pdn_core_vertical_layer $::env(PDN_VERTICAL_LAYER)
        set pdn_core_horizontal_layer $::env(PDN_HORIZONTAL_LAYER)

        if { [info exists ::env(PDN_CORE_VERTICAL_LAYER)] } {
            set pdn_core_vertical_layer $::env(PDN_CORE_VERTICAL_LAYER)
        }

        if { [info exists ::env(PDN_CORE_HORIZONTAL_LAYER)] } {
            set pdn_core_horizontal_layer $::env(PDN_CORE_HORIZONTAL_LAYER)
        }

        add_pdn_ring \
            -grid stdcell_grid \
            -layers "$pdn_core_vertical_layer $pdn_core_horizontal_layer" \
            -widths "$::env(PDN_CORE_RING_VWIDTH) $::env(PDN_CORE_RING_HWIDTH)" \
            -spacings "$::env(PDN_CORE_RING_VSPACING) $::env(PDN_CORE_RING_HSPACING)" \
            -core_offset "$::env(PDN_CORE_RING_VOFFSET) $::env(PDN_CORE_RING_HOFFSET)" \
            {*}$arg_list

        if { [info exists ::env(PDN_CORE_VERTICAL_LAYER)] } {
            add_pdn_connect \
                -grid stdcell_grid \
                -layers "$::env(PDN_CORE_VERTICAL_LAYER) $::env(PDN_HORIZONTAL_LAYER)"
        }

        if { [info exists ::env(PDN_CORE_HORIZONTAL_LAYER)] } {
            add_pdn_connect \
                -grid stdcell_grid \
                -layers "$::env(PDN_CORE_HORIZONTAL_LAYER) $::env(PDN_VERTICAL_LAYER)"
        }

        if { [info exists ::env(PDN_CORE_VERTICAL_LAYER)] && [info exists ::env(PDN_CORE_HORIZONTAL_LAYER)] } {
            add_pdn_connect \
                -grid stdcell_grid \
                -layers "$::env(PDN_CORE_VERTICAL_LAYER) $::env(PDN_CORE_HORIZONTAL_LAYER)"
        }

    } else {
        throw APPLICATION "PDN_CORE_RING cannot be used when PDN_MULTILAYER is set to false."
    }
}

# -----------------------------------------------------------------------------
# GPIHost: macro supply through full-height stripes
# SPDX-License-Identifier: Apache-2.0
# -----------------------------------------------------------------------------
# No macro grid is defined here (see the top of the file). Below: helper procedures, then two hooks
# into OpenROAD's pdngen. The hooks are installed once, at the very bottom.

# How far, in um, a stripe may run over a macro with no supply rectangle of its net below it. On
# the 256x32 macro this happens once per VDD-side column: the VDD! part ends and the VDDARRAY!
# part begins 6.64 um higher, and both are tied to the same core net.
set ::gpih_hole_limit_um 6.7

# Orientations of a macro in which its supply columns stay vertical (N, S, FS and FN as the flow
# calls them).
set ::gpih_column_orients {R0 R180 MX MY}

# Micrometres from database units, for messages.
proc gpih_um {dbu} {
    set per_um [[ord::get_db_block] getDbUnitsPerMicron]
    return [format "%.3f" [expr {double($dbu) / $per_um}]]
}

# All hard macro instances of the design.
proc gpih_macro_insts {} {
    set found [list]
    foreach candidate [[ord::get_db_block] getInsts] {
        if { [[$candidate getMaster] isBlock] } {
            lappend found $candidate
        }
    }
    return $found
}

# Supply pins of one macro. Returns two lists. First, the labels (instance/PIN) of all its power
# and ground pins. Second, their rectangles on one layer, as placed on the die (OpenDB already
# applies position and orientation of the instance), each as {label net x1 y1 x2 y2}.
proc gpih_supply_pins {inst wanted} {
    set labels [list]
    set rects [list]
    foreach term [$inst getITerms] {
        set lib_pin [$term getMTerm]
        if { [lsearch -exact {POWER GROUND} [$lib_pin getSigType]] < 0 } {
            continue
        }
        set label "[$inst getName]/[$lib_pin getName]"
        set pin_net [$term getNet]
        if { $pin_net eq "NULL" } {
            error "GPIHPDN BAD pin $label has no net; a PDN_MACRO_CONNECTIONS line must tie it"
        }
        lappend labels $label
        foreach item [$term getGeometries] {
            lassign $item layer box
            if { [$layer getName] ne $wanted } {
                continue
            }
            lappend rects [list $label [$pin_net getName] [$box xMin] [$box yMin] [$box xMax] [$box yMax]]
        }
    }
    return [list $labels $rects]
}

# Wire boxes of all special nets on one layer, vias left out, each as {net x1 y1 x2 y2}.
proc gpih_stripe_boxes {wanted} {
    set boxes [list]
    foreach net [[ord::get_db_block] getNets] {
        if { ![$net isSpecial] } {
            continue
        }
        foreach strap [$net getSWires] {
            foreach wire [$strap getWires] {
                if { [$wire isVia] || [[$wire getTechLayer] getName] ne $wanted } {
                    continue
                }
                lappend boxes [list [$net getName] [$wire xMin] [$wire yMin] [$wire xMax] [$wire yMax]]
            }
        }
    }
    return $boxes
}

# Walk up a stripe over the stretch where it lies on a macro, from lo to hi, and see whether the
# macro's supply rectangles hold it all the way. carriers lists the rectangles of the stripe's net
# that are wide enough to cover the stripe, each {label y1 y2}. Returns three things: a reason text (empty
# when the stripe is held), the gaps {y1 y2} it spans between rectangles, and the labels of the
# pins whose rectangles hold it.
proc gpih_follow_stripe {carriers lo hi hole_limit} {
    set reach $lo
    set carried_any 0
    set holes [list]
    set labels [list]
    foreach c [lsort -integer -index 1 $carriers] {
        lassign $c label y1 y2
        if { $y1 > $reach } {
            if { !$carried_any } {
                return [list "unsupported from y [gpih_um $reach] to [gpih_um $y1], no rectangle of this net there" {} {}]
            }
            if { $y1 - $reach > $hole_limit } {
                return [list "unsupported for [gpih_um [expr {$y1 - $reach}]] um (y [gpih_um $reach] to [gpih_um $y1]), more than the tolerated gap" {} {}]
            }
            lappend holes [list $reach $y1]
        }
        set carried_any 1
        lappend labels $label
        if { $y2 > $reach } {
            set reach $y2
        }
    }
    if { !$carried_any || $reach < $hi } {
        return [list "unsupported from y [gpih_um $reach] to [gpih_um $hi], no rectangle of this net there" {} {}]
    }
    return [list "" $holes [lsort -unique $labels]]
}

# Add one stripe piece (die coordinates) that joins two pin columns of the same net to the shape of the pin "label".
# Why: the LEF of the SRAM blocks Metal4 between the VDD! and the VDDARRAY! columns, although its
# GDS has no Metal4 there (tools/verify/top/check_sram_gap.py checks that for every stripe). Since
# 2026, OpenROAD's check_power_grid reports a stripe over such an obstruction as a short (PSM-0043)
# and LibreLane stops; it leaves out areas that belong to a pin of the macro. The piece added here
# is the stripe's own metal, already checked by gpih_follow_stripe. The rest of the obstruction
# stays in force for the check and the router. Only the flow's database changes, not the LEF or the
# GDS. (OpenROAD cannot delete an obstruction of a macro.)
proc gpih_bridge_gap {inst label layer x1 y1 x2 y2} {
    set outline [$inst getBBox]
    set facing [$inst getOrient]
    if { $facing eq "R0" || $facing eq "MX" } {
        set px1 [expr {$x1 - [$outline xMin]}]
        set px2 [expr {$x2 - [$outline xMin]}]
    } else {
        set px1 [expr {[$outline xMax] - $x2}]
        set px2 [expr {[$outline xMax] - $x1}]
    }
    if { $facing eq "R0" || $facing eq "MY" } {
        set py1 [expr {$y1 - [$outline yMin]}]
        set py2 [expr {$y2 - [$outline yMin]}]
    } else {
        set py1 [expr {[$outline yMax] - $y2}]
        set py2 [expr {[$outline yMax] - $y1}]
    }
    set pin_name [lindex [split $label "/"] end]
    set shape [lindex [[[$inst getMaster] findMTerm $pin_name] getMPins] 0]
    odb::dbBox_create $shape [[ord::get_db_tech] findLayer $layer] $px1 $py1 $px2 $py2
    puts "GPIHPDN bridge: pin $label extended by macro x [gpih_um $px1]..[gpih_um $px2] y [gpih_um $py1]..[gpih_um $py2] on $layer"
}

# The check, run once the stripes are in the database. Rules, for every macro: each of its supply
# pins is tied to a net; each wire on the stripe layer that overlaps the macro sits wholly inside
# supply rectangles that carry that wire's net (gaps up to gpih_hole_limit_um between two such
# rectangles are tolerated and noted); and each supply pin is reached by a stripe. Any breach is
# printed as "GPIHPDN BAD ..." and ends the step with an error.
proc gpih_verify_macro_supply {} {
    set design [ord::get_db_block]
    set layer $::env(PDN_VERTICAL_LAYER)
    set hole_limit [expr {round($::gpih_hole_limit_um * [$design getDbUnitsPerMicron])}]
    set hard_macros [gpih_macro_insts]
    if { [llength $hard_macros] == 0 } {
        puts "GPIHPDN no hard macro in the design, no macro supply to check"
        return
    }

    set faults [list]
    set boxes [dict create]
    set rects [dict create]
    set served [dict create]
    foreach inst $hard_macros {
        set name [$inst getName]
        set facing [$inst getOrient]
        set outline [$inst getBBox]
        puts "GPIHPDN macro $name: orientation $facing, box [gpih_um [$outline xMin]] [gpih_um [$outline yMin]] [gpih_um [$outline xMax]] [gpih_um [$outline yMax]] um, placement [$inst getPlacementStatus]"
        if { [lsearch -exact $::gpih_column_orients $facing] < 0 } {
            lappend faults "$name has orientation $facing, which turns its supply columns sideways"
            continue
        }
        lassign [gpih_supply_pins $inst $layer] labels pin_rects
        foreach label $labels {
            dict set served $label 0
        }
        dict set rects $name $pin_rects
        dict set boxes $name [list [$outline xMin] [$outline yMin] [$outline xMax] [$outline yMax]]
    }

    foreach stripe [gpih_stripe_boxes $layer] {
        lassign $stripe net sx1 sy1 sx2 sy2
        dict for {name box} $boxes {
            lassign $box mx1 my1 mx2 my2
            if { $sx2 <= $mx1 || $sx1 >= $mx2 || $sy2 <= $my1 || $sy1 >= $my2 } {
                continue
            }
            set lo [expr {max($sy1, $my1)}]
            set hi [expr {min($sy2, $my2)}]
            set carriers [list]
            foreach r [dict get $rects $name] {
                lassign $r label rnet rx1 ry1 rx2 ry2
                if { $rnet eq $net && $rx1 <= $sx1 && $rx2 >= $sx2 && $ry2 > $lo && $ry1 < $hi } {
                    lappend carriers [list $label $ry1 $ry2]
                }
            }
            set what "$net stripe x [gpih_um $sx1]..[gpih_um $sx2] over $name"
            lassign [gpih_follow_stripe $carriers $lo $hi $hole_limit] reason holes labels
            if { $reason ne "" } {
                lappend faults "$what: $reason"
                continue
            }
            foreach h $holes {
                puts "GPIHPDN note: $what spans the gap y [gpih_um [lindex $h 0]]..[gpih_um [lindex $h 1]] between two rectangles of the same net"
            }
            foreach h $holes {
                gpih_bridge_gap [$design findInst $name] [lindex $labels 0] $layer $sx1 [lindex $h 0] $sx2 [lindex $h 1]
            }
            foreach label $labels {
                dict incr served $label
            }
            puts "GPIHPDN ok: $what is held by [join $labels {, }]"
        }
    }

    dict for {label count} $served {
        puts "GPIHPDN pin $label: $count stripe(s)"
        if { $count == 0 } {
            lappend faults "no stripe touches pin $label"
        }
    }
    if { [llength $faults] > 0 } {
        foreach line $faults {
            puts "GPIHPDN BAD $line"
        }
        error "GPIHPDN: [llength $faults] problem(s) in the macro supply; see the GPIHPDN BAD lines"
    }

    # LibreLane's connectivity check, which follows pdngen, merely prints a warning when it fails.
    # Here the same check is run so that a failure raises an error and ends the step.
    foreach net [list {*}$::env(VDD_NETS) {*}$::env(GND_NETS)] {
        puts "GPIHPDN connectivity check of net $net"
        check_power_grid -net $net
    }
}

# Call a pdn:: stage with every fixed macro temporarily marked "placed", and put the old status back
# afterwards, also if the stage fails. pdngen takes only a FIXED macro for an obstacle, so with the
# macro marked "placed" the stripes are drawn straight through its pin columns. The mark cannot
# cover all of pdngen: its first stage, pdn::check_setup, stops with PDN-0234 and PDN-0235 ("has not
# been placed and fixed") for a macro that is merely placed (seen on this host).
proc gpih_hold_macros_free {builder args} {
    set held [list]
    foreach inst [gpih_macro_insts] {
        if { [$inst isFixed] } {
            lappend held [list $inst [$inst getPlacementStatus]]
            $inst setPlacementStatus PLACED
        }
    }
    try {
        return [$builder {*}$args]
    } finally {
        foreach item $held {
            lassign $item inst was
            $inst setPlacementStatus $was
        }
    }
}

# The hooks wrap two of the four stages that OpenROAD's pdngen runs one after the other:
# pdn::check_setup, pdn::build_grids, pdn::write_to_db, pdn::reset_shapes. They are installed
# once; reading this file a second time in the same process leaves them as they are.
# Up to spring 2026 pdngen called the four stages itself (LibreLane 3.1.0.dev4). Later versions
# (LibreLane 3.1.0) call pdn::run_pdngen, which runs all four in compiled code, where a hook on a stage
# has no effect. There pdn::run_pdngen is replaced by the same four calls in Tcl.
# A version of pdngen that uses neither form is an error here: without the hooks the macro has no supply.
if { [info commands ::gpih_stage_build_grids] eq "" } {
    rename ::pdn::build_grids ::gpih_stage_build_grids
    proc ::pdn::build_grids {args} {
        return [gpih_hold_macros_free ::gpih_stage_build_grids {*}$args]
    }

    rename ::pdn::write_to_db ::gpih_stage_write_to_db
    proc ::pdn::write_to_db {args} {
        set result [::gpih_stage_write_to_db {*}$args]
        gpih_verify_macro_supply
        return $result
    }

    set pdngen_body [info body ::pdngen]
    if { [string first "pdn::run_pdngen" $pdngen_body] >= 0 } {
        rename ::pdn::run_pdngen ::gpih_compiled_run_pdngen
        proc ::pdn::run_pdngen {trim add_pins failed_via_report} {
            ::pdn::check_setup
            ::pdn::build_grids $trim
            ::pdn::write_to_db $add_pins $failed_via_report
            ::pdn::reset_shapes
        }
    } elseif { [string first "pdn::build_grids" $pdngen_body] < 0 } {
        error "GPIHPDN BAD this version of pdngen calls neither pdn::run_pdngen nor pdn::build_grids; the macro would get no supply"
    }
}
