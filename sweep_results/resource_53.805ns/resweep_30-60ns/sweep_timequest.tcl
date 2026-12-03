package require ::quartus::sta
package require ::quartus::project

project_open integer_multiplier_uart
create_timing_netlist
set file [open integer_multiplier_uart.sdc]
set sdc [read $file]
close $file
set clock_exists 0
foreach_in_collection corner [get_available_operating_conditions] {
    set_operating_conditions $corner
    foreach period $quartus(args) {
        if {$clock_exists} {
            remove_clock CLOCK_50
        }
        if {[regsub -- {-period [0-9.]+} $sdc "-period $period" constraints] != 1} {
            error "Expected one clock period in the SDC"
        }
        eval $constraints
        set clock_exists 1
        update_timing_netlist
        puts "SAMPLE $period $corner"
        foreach {check flag} {setup setup hold hold recovery recovery removal removal minimum_pulse_width mpw} {
            foreach domain [get_clock_domain_info -$flag] {
                lassign $domain name slack tns edge_tns
                puts "SLACK $check $name $slack $tns"
            }
        }
        if {[string match -nocase {*slow*} $corner]} {
            report_clock_fmax_summary -stdout
        }
        flush stdout
    }
}
delete_timing_netlist
project_close
