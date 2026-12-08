let win = $nu.os-info.name == "windows"
let target = $env.target_platform
let cross = ($env.CONDA_BUILD_CROSS_COMPILATION? | default "0") == "1"
let jobs = $"-j($env.CPU_COUNT)"

# configure and make are shell programs, so on Windows they run in MSYS2.
# Everything goes below Library/ there, and autotools need forward slashes.
let prefix = if $win { $env.LIBRARY_PREFIX | str replace --all '\' '/' } else { $env.PREFIX }
let src = if $win { $env.SRC_DIR | str replace --all '\' '/' } else { $env.SRC_DIR }

def posix [path: string] {
  if $nu.os-info.name == "windows" { ^cygpath -u $path | str trim } else { $path }
}

# Run a command in `dir` through bash. On Windows the working directory nu
# hands down has backslashes, which configure rejects as unsafe.
def --wrapped in-dir [dir: string, ...cmd: string] {
  ^bash -c 'cd "$0" && exec "$@"' (posix $dir) ...$cmd
}

def --wrapped configure [dir: string, ...args: string] {
  try { in-dir $dir ...$args } catch {
    print (open --raw $"($dir)/config.log")
    exit 1
  }
}

# There is a race-condition in the build system.
def --wrapped build [dir: string, jobs: string, ...args: string] {
  try { in-dir $dir make $jobs ...$args } catch { in-dir $dir make -j1 ...$args }
}

def edit [file: string, pattern: string, replacement: string] {
  open --raw $file
  | str replace --all --regex --no-expand $pattern $replacement
  | save --force $file
}

hide-env --ignore-errors TEXMFCNF
$env.LANG = "C"

mut config_extra = []
mut make_extra = []
mut host = ($env.HOST? | default "")
mut build = ($env.BUILD? | default "")

if $target =~ "ppc" {
  # luajit is incompatible with powerpc.
  $config_extra = [--disable-luajittex --disable-mfluajit]
}

if $win {
  # rattler-build presets BUILD to a triplet that config.sub rejects.
  $host = "x86_64-w64-mingw32"
  $build = $host
  # The mingw activation leaves the flags empty, which would mean no
  # optimization. gcc >=14 rejects bundled zziplib's use of the 32-bit mingw
  # read()/write(), and pdftex's bundled regex (only built for mingw) defines
  # its own bool, which is a keyword in gcc 15's default C23.
  $env.CFLAGS = $"($env.CFLAGS? | default '-O2') -std=gnu17 -Wno-error=incompatible-pointer-types"
  $env.CXXFLAGS = ($env.CXXFLAGS? | default "-O2")
  $env.CPPFLAGS = $"($env.CPPFLAGS? | default '') -I($prefix)/include"
  $env.LDFLAGS = $"($env.LDFLAGS? | default '') -L($prefix)/lib"
  # libpaper's Makefile hardcodes "AR = ar", which only exists host-prefixed.
  $make_extra = [$"AR=($host)-ar"]
  # Without symlinks LN_S is "cp -pR", which needs the destination spelled out.
  edit $"($src)/libs/luajit/Makefile.in" '\$\(LN_S\) native/luajit\.h.*' '$(LN_S) native/luajit.h $@'
  # The texlua "links" are installed from .libs/, where libtool only puts
  # the engines when they link shared libtool libraries; ours are in-place.
  edit $"($src)/texk/web2c/Makefile.in" '\.libs/lua' 'lua'
  # shortcut: the .exe launchers for the perl/lua/shell scripts are not
  # shipped; runscript.exe is not in the tarball and needs luatex built as a
  # DLL. Upgrade when those scripts are wanted on Windows.
  (edit $"($src)/texk/texlive/linked_scripts/Makefile.in"
    `\$\(INSTALL_SCRIPT\) '?(\$\(runscript\)|\$\(top_srcdir\)/\$\(WIN_WRAPPER\)/runscript\.(dll|exe))'?` ': ')
}

# Using texlive just does not work, various sub-parts ignore that and use PREFIX/share
let share = $"($prefix)/share"

# The share dir as written into texmf.cnf (and so compiled into kpathsea).
# On unix the prefix is relocated at install time, including in the binaries.
# conda does not relocate binaries on Windows, so use kpathsea's own
# binary-relative lookup there: $SELFAUTODIR is the parent of Library/bin.
let cnf_share = if $win { "$SELFAUTODIR/share" } else { $share }

# kpathsea scans the texmf.cnf file to set up its hardcoded paths, so set them
# up before building. It doesn't seem to handle multivalued TEXMFCNF entries,
# so we patch that up after install.
let cnf = $"($src)/texk/kpathsea/texmf.cnf"
edit $cnf 'TEXMFROOT =.*' $"TEXMFROOT = ($cnf_share)"
edit $cnf 'TEXMFLOCAL =.*' $"TEXMFLOCAL = ($cnf_share)/texmf-local"
edit $cnf '(?ms)^TEXMFCNF.*?^\}[^\n]*\n' ''
edit $cnf '%TEXMFCNF =.*' $"TEXMFCNF = ($cnf_share)/texmf-dist/web2c"

let pc_sep = if $win { ";" } else { ":" }
$env.PKG_CONFIG_LIBDIR = $"($prefix)/lib/pkgconfig($pc_sep)($prefix)/share/pkgconfig"

mkdir $"($share)/tlpkg/TeXLive"
mkdir $"($share)/texmf-dist/scripts/texlive"

let common = [
  $"--datarootdir=($share)"
  --disable-all-pkgs
  --disable-native-texlive-build
  --disable-ipc
  --disable-debug
  --disable-dependency-tracking
  --disable-mf
  --disable-pmp
  --disable-upmp
  --disable-aleph
  --disable-eptex
  --disable-euptex
  --disable-luatex
  --disable-luajittex
  --disable-uptex
  --enable-web2c
  --without-x
]

# When cross-compiling, we need to build tangle natively and the
# dependencies, so we need to build the whole thing.
if $cross {
  let native = $"($src)/native_build"
  let build_prefix = $env.BUILD_PREFIX
  let build_triplet = $build
  let extra = $config_extra
  let cc = $env.CC_FOR_BUILD
  mkdir $native
  with-env {
    CC: $cc
    CXX: $env.CXX_FOR_BUILD
    OBJCXX: $env.CXX_FOR_BUILD
    AR: (^$cc -print-prog-name=ar | str trim)
    NM: (^$cc -print-prog-name=nm | str trim)
    LD: (^$cc -print-prog-name=ld | str trim)
    LDFLAGS: ($env.LDFLAGS | str replace --all $env.PREFIX $build_prefix)
    PKG_CONFIG_PATH: $"($build_prefix)/lib/pkgconfig"
  } {
    (configure $native ../configure $"--prefix=($build_prefix)"
      $"--host=($build_triplet)" $"--build=($build_triplet)"
      ...$common --with-system-icu=yes ...$extra)
    build $native $jobs
  }
  # Point to the locations of the tangle executables.
  let web2c = $"($native)/texk/web2c"
  $env.TANGLEBOOT = $"($web2c)/tangleboot"
  $env.TANGLE = $"($web2c)/tangle"
  $env.CTANGLEBOOT = $"($web2c)/ctangleboot"
  $env.CTANGLE = $"($web2c)/ctangle"
  $env.TIE = $"($web2c)/tie"
  $env.OTANGLE = $"($web2c)/otangle"
  # Use the native build of himktables.
  edit $"($src)/texk/web2c/Makefile.in" '\./himktables' $"($web2c)/himktables"
}

# The Makefile also expects OBJCXX to be set. This is vital
# for cross-compiling, but we should be using the correct compiler
# aliases everywhere.
$env.OBJCXX = $env.CXX
$env.BUILDCC = ($env.CC_FOR_BUILD? | default "")

# The Makefiles hand ":"-separated search paths (WEBINPUTS=.:$(srcdir)) to
# the freshly built native tangle. MSYS only translates those to the ";"
# form Windows binaries need when srcdir is an absolute POSIX path.
let configure_script = if $win { $"(posix $src)/configure" } else { "../configure" }

# We need to package graphite2 to be able to use it harfbuzz.
# Using our cairo breaks the recipe and `mpfr` is not found triggering the library from TL tree.
let tmp = $"($src)/tmp_build"
mkdir $tmp
(configure $tmp $configure_script $"--prefix=($prefix)"
  $"--host=($host)" $"--build=($build)"
  ...$common
  --enable-silent-rules
  --enable-tex
  --enable-etex
  --enable-pdftex
  --enable-xetex
  --enable-web-progs
  --enable-texlive
  --enable-dvipdfm-x
  --with-system-icu
  --with-system-gmp
  --with-system-cairo
  --with-system-pixman
  --with-system-freetype2
  --with-system-libpng
  --with-system-zlib
  --with-system-mpfr
  --with-system-harfbuzz
  --with-system-graphite2
  ...$config_extra)
build $tmp $jobs ...$make_extra
# make check reads files from the installation prefix:
in-dir $tmp make install $jobs ...$make_extra
# Only do make check tests on native osx builds: it segfaults in two tests on
# linux at -O2, and the shell tests assume unix so it is not run on Windows.
if not $cross and $target =~ "osx" {
  with-env {VERBOSE: "1", LC_ALL: "C"} { in-dir $tmp make check }
}

# Remove info and man pages.
rm -rf $"($share)/man" $"($share)/info"

(edit $"($share)/texmf-dist/web2c/texmf.cnf" 'TEXMFCNF =.*'
  $"TEXMFCNF = {($cnf_share)/texmf-local/web2c, ($cnf_share)/texmf-dist/web2c}")

# pdflatex and latex are pdftex under another name.
for name in [pdflatex latex] {
  if $win {
    # No symlinks in Windows packages; pdftex picks its format from its name.
    cp $"($prefix)/bin/pdftex.exe" $"($prefix)/bin/($name).exe"
  } else {
    ^ln -s $"($prefix)/bin/pdftex" $"($prefix)/bin/($name)"
  }
}
