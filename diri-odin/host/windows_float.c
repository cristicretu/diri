// What Microsoft's C library defines for programs that use floating point; mingw's doesn't, and the
// Windows helper is linked with mingw (build.sh).
int _fltused = 0;
