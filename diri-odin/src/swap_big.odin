package diri

import "core:slice"

// Swaps two large values where they are. `a, b = b, a` and `a, b = c, d` load each side whole, as one
// value: for a struct of a few kilobytes LLVM turns that into a load per byte, and building one such
// line took minutes. One assignment per line copies memory and is fine (scripts/big_copies.py finds them).
swap_big :: #force_inline proc(a, b: ^$T) {
	slice.ptr_swap_non_overlapping(a, b, size_of(T))
}
