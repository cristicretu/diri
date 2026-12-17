package diri

// Repeatable pseudo-randomness for anything drawn or played: the same input gives the same bits on
// every machine, in Odin and in the shaders (shader.metal and plat/quad.shader carry hash_u32 too).
// Integers all the way: sin(x) * 43758.5453 depends on the last digits of each GPU's and libm's sine.

// lowbias32 (Chris Wellons, public domain): every input bit reaches every output bit.
hash_u32 :: proc "contextless" (v: u32) -> u32 {
	h := v
	h ~= h >> 16
	h *= 0x7feb352d
	h ~= h >> 15
	h *= 0x846ca68b
	h ~= h >> 16
	return h
}

// Several whole numbers to one, in order.
hash_mix :: proc "contextless" (a, b: u32, c: u32 = 0) -> u32 {
	return hash_u32(a + hash_u32(b + hash_u32(c + 0x9e3779b9)))
}

// The top 24 bits as 0 ..< 1, all of them exact in an f32.
hash_unit :: proc "contextless" (h: u32) -> f32 {
	return f32(h >> 8) / 0x1000000
}

// SplitMix64: moves the state on and returns the next 64 bits. Every call is independent of the rest.
splitmix64 :: proc "contextless" (state: ^u64) -> u64 {
	state^ += 0x9e3779b97f4a7c15
	z := state^
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return z ~ (z >> 31)
}
