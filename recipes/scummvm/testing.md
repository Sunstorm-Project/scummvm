# ScummVM 2026.4.0 on Solaris 7 SPARC

Built with GCC 15.3 and the pinned Solaris runtime. The exact SVR4 package installed on an emulated SPARCstation 4 with every declared dependency check enabled and passed `pkgchk`.

Solaris `ldd -r` resolved the private SDL 2.32.10 library from `/opt/sst/libexec/scummvm/lib` and reported no unresolved symbols. The installed launcher reported version 2026.4.0 and listed the DGDS engine with the dummy video driver.

The test covers package installation, dynamic linking, and headless launcher commands. GUI, audio, gameplay, and physical TCX behavior remain to be verified.
