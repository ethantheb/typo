package editor

import "core:testing"

// The wheel in full-screen programs: a click per notch to one reporting the
// mouse, a touchpad's included; arrow keys, `lines` a notch, to one without


@(test)
test_program_wheel_click_per_notch :: proc(t: ^testing.T) {
	// A wheel's notch: one click, or three arrows
	rest: f32
	testing.expect_value(t, program_wheel_steps(&rest, 1, true, 3), 1)
	testing.expect_value(t, program_wheel_steps(&rest, -2, true, 3), -2)
	rest = 0
	testing.expect_value(t, program_wheel_steps(&rest, 1, false, 3), 3)

	// A touchpad's notch in tenths: one click once they add up to a notch
	rest = 0
	clicks := 0
	for _ in 0 ..< 10 {
		clicks += program_wheel_steps(&rest, 0.1, true, 3)
	}
	testing.expect_value(t, clicks, 1)

	// Arrows go a row's worth at a time
	rest = 0
	arrows := 0
	for _ in 0 ..< 10 {
		arrows += program_wheel_steps(&rest, 0.1, false, 3)
	}
	testing.expect_value(t, arrows, 3)

	// Turning back drops what was left the other way
	rest = 0.9
	testing.expect_value(t, program_wheel_steps(&rest, -0.5, true, 3), 0)
	testing.expect_value(t, rest, f32(-0.5))
}
