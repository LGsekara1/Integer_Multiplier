
set TB_PATH {C:/MORA_ACADEMICS/SEM_5/EN3021 DSD/Integer_multiplier_final/uart_mult_package/tb/tb_core_check.sv}

foreach arch {1 2 3 4} {

    catch {quit -sim}

    echo "========================================"
    echo "SIMULATING ARCHITECTURE A$arch"
    echo "========================================"

    vlog -sv +define+ARCH_$arch -work work $TB_PATH

    vsim -voptargs=+acc work.tb_core_check

    onfinish stop

    add wave -radix hexadecimal sim:/tb_core_check/A
    add wave -radix hexadecimal sim:/tb_core_check/B
    add wave -radix hexadecimal sim:/tb_core_check/C
    add wave -radix hexadecimal sim:/tb_core_check/expected
    add wave -radix unsigned sim:/tb_core_check/tests
    add wave -radix unsigned sim:/tb_core_check/errors

    run -all

    wave zoom full
}
