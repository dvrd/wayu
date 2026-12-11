package test_wayu

import wayu "../../src"
import "core:strings"
import "core:testing"

@(test)
test_native_echo_escapes :: proc(t: ^testing.T) {
	expand :: proc(s: string, format: bool) -> (string, bool) {
		b := strings.builder_make(context.temp_allocator)
		stop := wayu.native_write_escapes(&b, s, format)
		return strings.to_string(b), stop
	}
	out, stop := expand(`a\tb\n\x41\0101\\`, false)
	testing.expect_value(t, out, "a\tb\nAA\\")
	testing.expect(t, !stop)
	out, stop = expand(`kept\cdropped`, false)
	testing.expect_value(t, out, "kept")
	testing.expect(t, stop)
	// A printf format takes \NNN without the leading 0 and keeps \c.
	out, stop = expand(`\101\c\q`, true)
	testing.expect_value(t, out, "A\\c\\q")
	testing.expect(t, !stop)
}

@(test)
test_native_printf_numbers :: proc(t: ^testing.T) {
	Int_Case :: struct {
		arg:   string,
		value: i64,
		ok:    bool,
	}
	for c in ([]Int_Case {
			{"42", 42, true},
			{" -7", -7, true},
			{"0x1f", 31, true},
			{"010", 8, true},
			{"'A", 65, true},
			{"", 0, true},
			{"12abc", 12, false},
			{"abc", 0, false},
		}) {
		value, ok := wayu.native_printf_int(c.arg)
		testing.expectf(t, value == c.value && ok == c.ok, "%q: got %d %v", c.arg, value, ok)
	}

	Spec_Case :: struct {
		spec:  wayu.Native_Printf_Spec,
		value: i64,
		want:  string,
	}
	for c in ([]Spec_Case {
			{{precision = -1, conv = 'd'}, -7, "-7"},
			{{precision = -1, conv = 'd', zero = true, width = 5}, 42, "00042"},
			{{precision = -1, conv = 'd', zero = true, width = 5}, -42, "-0042"},
			{{precision = 3, conv = 'd'}, 7, "007"},
			{{precision = -1, conv = 'd', plus = true}, 3, "+3"},
			{{precision = -1, conv = 'x', hash = true}, 255, "0xff"},
			{{precision = -1, conv = 'X'}, 255, "FF"},
			{{precision = -1, conv = 'o', hash = true}, 8, "010"},
			{{precision = 0, conv = 'd'}, 0, ""},
		}) {
		got := wayu.native_printf_integer(c.spec, c.value)
		testing.expectf(t, got == c.want, "%v %d: got %q, want %q", c.spec, c.value, got, c.want)
	}

	testing.expect(t, wayu.native_printf_supported(`%s %-5d %#x %b %% \%f`))
	testing.expect(t, !wayu.native_printf_supported(`%.2f`))
	testing.expect(t, !wayu.native_printf_supported(`%q`))
}

@(test)
test_native_test_expressions :: proc(t: ^testing.T) {
	Case :: struct {
		args:   []string,
		result: bool,
	}
	for c in ([]Case {
			{{}, false},
			{{""}, false},
			{{"x"}, true},
			{{"!", ""}, true},
			{{"-n", ""}, false},
			{{"-z", ""}, true},
			{{"a", "=", "a"}, true},
			{{"a", "!=", "a"}, false},
			{{"abc", "<", "abd"}, true},
			{{" 5 ", "-eq", "5"}, true},
			{{"3", "-lt", "10"}, true},
			{{"!", "a", "=", "b"}, true},
			{{"(", "a", "=", "a", ")"}, true},
			{{"a", "=", "b", "-o", "c", "=", "c"}, true},
			{{"a", "=", "a", "-a", "!", "b", "=", "b"}, false},
			{{"(", "x", ")"}, true},
		}) {
		test := wayu.Native_Test {
			args = c.args,
		}
		got := wayu.native_test_args(&test, c.args)
		testing.expectf(
			t,
			got == c.result && test.err == "" && !test.unknown,
			"%v: got %v (err %q, unknown %v)",
			c.args,
			got,
			test.err,
			test.unknown,
		)
	}

	bad := wayu.Native_Test{}
	_ = wayu.native_test_args(&bad, {"x", "-eq", "1"})
	testing.expect(t, strings.contains(bad.err, "integer expression expected"))
	unknown := wayu.Native_Test{}
	_ = wayu.native_test_args(&unknown, {"-v", "NAME"})
	testing.expect(t, unknown.unknown)
}
