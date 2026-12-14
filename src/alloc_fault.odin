package wayu

import "base:runtime"
import "core:mem/virtual"
import "core:sys/posix"

// What wayu does when an allocation fails: stop.
//
// Odin hands back nil or an empty string for a failed allocation, and code
// that doesn't check carries on with it. A sweep that failed each allocation
// in turn found the consequences: `alias list` and `build` exited 0 with
// wrong output, a parsed command line was mangled so the native shell ran a
// command named `=$(echo hi)`, and `build` with an empty config path looked
// for /wayu.toml and tried to create /.wayu.lock. Bounds checks and nil
// dereferences crashed elsewhere.
//
// Every allocation through context.allocator and the temp allocators goes
// through a fail-stop wrapper instead: a failed allocation or resize
// restores the terminal, prints "wayu: out of memory" and exits with
// EXIT_OSERR (71) before anything can use the missing memory. Memory budgets
// rely on this: an allocator over its budget fails, and this stops.
//
// Fault injection, for testing: built with -define:WAYU_ALLOC_FAULT=true
// (never in releases), WAYU_ALLOC_FAIL_AT=N fails the Nth allocation or
// resize, and WAYU_ALLOC_COUNT=1 prints how many there were at exit.
WAYU_ALLOC_FAULT :: #config(WAYU_ALLOC_FAULT, false)

Fail_Stop :: struct {
	backing: runtime.Allocator,
}

@(private = "file")
alloc_fault_count: int
@(private = "file")
alloc_fault_at: int

fail_stop_allocator :: proc(f: ^Fail_Stop) -> runtime.Allocator {
	return {procedure = fail_stop_proc, data = f}
}

fail_stop_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	f := (^Fail_Stop)(data)
	allocates := false
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		allocates = true
		when WAYU_ALLOC_FAULT {
			alloc_fault_count += 1
			if alloc_fault_count == alloc_fault_at {
				fail_stop_out_of_memory()
			}
		}
	}
	memory, err := f.backing.procedure(
		f.backing.data,
		mode,
		size,
		alignment,
		old_memory,
		old_size,
		loc,
	)
	if allocates && err != .None {
		fail_stop_out_of_memory()
	}
	return memory, err
}

// An arena's allocator behind the fail-stop wrapper f, which must live as
// long as the allocator is used (declare it next to the arena).
fail_stop_arena :: proc(f: ^Fail_Stop, arena: ^virtual.Arena) -> runtime.Allocator {
	f.backing = virtual.arena_allocator(arena)
	return fail_stop_allocator(f)
}

// Restore the terminal, say why, and exit 71. Async-signal-safe calls only:
// nothing here allocates.
fail_stop_out_of_memory :: proc "contextless" () -> ! {
	message := "wayu: out of memory; stopping before anything uses the missing memory\n"
	posix.write(posix.STDERR_FILENO, raw_data(message), len(message))
	alloc_fault_report()
	wayu_exit(EXIT_OSERR)
}

// Read WAYU_ALLOC_FAIL_AT in a fault build. Called once at startup.
alloc_fault_configure :: proc() {
	when WAYU_ALLOC_FAULT {
		n := 0
		for c in string(posix.getenv("WAYU_ALLOC_FAIL_AT")) {
			if c < '0' || c > '9' || n > 1_000_000_000 {
				return
			}
			n = n * 10 + int(c - '0')
		}
		alloc_fault_at = n
	}
}

// With WAYU_ALLOC_COUNT set in a fault build, write "wayu-alloc-count N" to
// stderr. Called on every exit path (wayu_exit is contextless, hence the
// hand-made digits).
alloc_fault_report :: proc "contextless" () {
	when WAYU_ALLOC_FAULT {
		if posix.getenv("WAYU_ALLOC_COUNT") == nil {
			return
		}
		digits: [32]u8
		i := len(digits)
		n := alloc_fault_count
		for {
			i -= 1
			digits[i] = u8('0' + n % 10)
			n /= 10
			if n == 0 {
				break
			}
		}
		prefix := "wayu-alloc-count "
		posix.write(posix.STDERR_FILENO, raw_data(prefix), len(prefix))
		posix.write(posix.STDERR_FILENO, &digits[i], uint(len(digits) - i))
		posix.write(posix.STDERR_FILENO, raw_data(string("\n")), 1)
	}
}

// The wrappers main installs around the heap and the process temp arena.
fail_stop_heap, fail_stop_temp: Fail_Stop
