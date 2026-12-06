# Run from uart_mult_package with: do run_width_waveforms.do 3
set arch 1
if {[info exists 1]} {
    set arch [set 1]
}
if {$arch ni {1 2 3 4}} {
    error "Select architecture 1, 2, 3, or 4."
}
if {![file isfile tb/tb_width_waveforms.sv]} {
    error "Run this script from the uart_mult_package directory."
}

catch {quit -sim}
if {![file isdirectory width_wave_work]} {
    vlib width_wave_work
}
vlog -sv -work width_wave_work {*}[glob rtl/*.sv] tb/tb_width_waveforms.sv
vsim -voptargs=+acc -gARCH=$arch -wlf width_A${arch}.wlf width_wave_work.tb_width_waveforms
onfinish stop
view wave

set tb sim:/tb_width_waveforms
add wave -radix unsigned $tb/architecture $tb/operand_width
add wave -radix hexadecimal $tb/operand_a $tb/operand_b $tb/product $tb/expected_product
add wave $tb/product_valid
add wave -group {Product words, MSB first} -radix hexadecimal \
    $tb/product_word3 $tb/product_word2 $tb/product_word1 $tb/product_word0
add wave -divider {Serial and core detail}
add wave $tb/uart_to_fpga $tb/uart_from_fpga
add wave -radix unsigned $tb/dut/u_ctrl/product_step
add wave -radix hexadecimal $tb/dut/mult_a $tb/dut/mult_b $tb/dut/mult_c

run -all
wave zoom full
