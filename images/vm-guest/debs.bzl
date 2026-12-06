"""The Debian packages the image is built with and from, each pinned by URL, SHA-256 and size: Ubuntu
24.04 (noble) packages of the release pocket, from the Ubuntu archive."""

# The kernel's toolchain: make, gcc 13, binutils, flex, bison, bc, the C library's headers and what they
# need. `js-vm-image deb-tree` puts them in one directory, and the kernel build runs from it.
TOOLCHAIN = [
    {"name": "bc", "url": "https://archive.ubuntu.com/ubuntu/pool/main/b/bc/bc_1.07.1-3ubuntu4_amd64.deb", "sha256": "cb85d5929476088533b3c5e1db2de5ab4593a69fa54243710f762197dbaea60d", "size": 85264},
    {"name": "binutils", "url": "https://archive.ubuntu.com/ubuntu/pool/main/b/binutils/binutils_2.42-4ubuntu2_amd64.deb", "sha256": "da90122a4711baa677e291627414c700c56b4c723700541af496a1c78999ccc7", "size": 18038},
    {"name": "binutils-common", "url": "https://archive.ubuntu.com/ubuntu/pool/main/b/binutils/binutils-common_2.42-4ubuntu2_amd64.deb", "sha256": "0f5be03f1a6237bb7f156f0e8a25223cf2f209b75c591e4e741214f2e203aa48", "size": 239232},
    {"name": "binutils-x86-64-linux-gnu", "url": "https://archive.ubuntu.com/ubuntu/pool/main/b/binutils/binutils-x86-64-linux-gnu_2.42-4ubuntu2_amd64.deb", "sha256": "1f3770dce907c26493217393ed24ca7484443381cafd04c81d6a6bef702b7416", "size": 2469014},
    {"name": "bison", "url": "https://archive.ubuntu.com/ubuntu/pool/main/b/bison/bison_3.8.2+dfsg-1build2_amd64.deb", "sha256": "18f487c400da3e968a44ecb3783a443641bcd14e2b080ed9ed1167f4aa2c1612", "size": 748688},
    {"name": "cpp-13-x86-64-linux-gnu", "url": "https://archive.ubuntu.com/ubuntu/pool/main/g/gcc-13/cpp-13-x86-64-linux-gnu_13.2.0-23ubuntu4_amd64.deb", "sha256": "b62ca3e8fe6fee933e1e92ab4330a666c09374ae6c49d5c01144142746e409f3", "size": 11160560},
    {"name": "flex", "url": "https://archive.ubuntu.com/ubuntu/pool/main/f/flex/flex_2.6.4-8.2build1_amd64.deb", "sha256": "c5604f55827b50e3f568b4731b7799f86b147454c867be02bc141d9d8ce561ff", "size": 300754},
    {"name": "gcc-13", "url": "https://archive.ubuntu.com/ubuntu/pool/main/g/gcc-13/gcc-13_13.2.0-23ubuntu4_amd64.deb", "sha256": "03170f01bec12ab5a0907c16ad8f439ed3184cedfbb8ea51ba0d8ddd19d787e7", "size": 482052},
    {"name": "gcc-13-base", "url": "https://archive.ubuntu.com/ubuntu/pool/main/g/gcc-13/gcc-13-base_13.2.0-23ubuntu4_amd64.deb", "sha256": "2613608b046eb9416878fa4e30aa8e34831775bb0cc7ae6efef6d230986dbb5a", "size": 48958},
    {"name": "gcc-13-x86-64-linux-gnu", "url": "https://archive.ubuntu.com/ubuntu/pool/main/g/gcc-13/gcc-13-x86-64-linux-gnu_13.2.0-23ubuntu4_amd64.deb", "sha256": "92f94ad8c5d42472fd032f7820aaeb9df2cc08559ef062a3a277573c03d26a08", "size": 21869806},
    {"name": "libbinutils", "url": "https://archive.ubuntu.com/ubuntu/pool/main/b/binutils/libbinutils_2.42-4ubuntu2_amd64.deb", "sha256": "379b737386276ec099bf1fa4802d1ca6a4f020f2a81085b14caafac42ef7aec2", "size": 571736},
    {"name": "libc-dev-bin", "url": "https://archive.ubuntu.com/ubuntu/pool/main/g/glibc/libc-dev-bin_2.39-0ubuntu8_amd64.deb", "sha256": "e1d2c6e9e6a4fa06a48703f57e1fad6dd643625eb0a4dd700c156d3a31e7689f", "size": 20406},
    {"name": "libc6", "url": "https://archive.ubuntu.com/ubuntu/pool/main/g/glibc/libc6_2.39-0ubuntu8_amd64.deb", "sha256": "af36c7ac770770fe3d3c10e85d6bc538e76e57570ba7db7d397fb9f654783ef3", "size": 3264806},
    {"name": "libc6-dev", "url": "https://archive.ubuntu.com/ubuntu/pool/main/g/glibc/libc6-dev_2.39-0ubuntu8_amd64.deb", "sha256": "1f03b79223d9cf1a6ed3a648f6942619dcb97b2884dba8fd12e262b6771e247a", "size": 2123840},
    {"name": "libcrypt-dev", "url": "https://archive.ubuntu.com/ubuntu/pool/main/libx/libxcrypt/libcrypt-dev_4.4.36-4build1_amd64.deb", "sha256": "2edff420ef80b4a3f3751e65c33423ef30e563122a58b759e4854ea8d84ba1b1", "size": 111780},
    {"name": "libctf-nobfd0", "url": "https://archive.ubuntu.com/ubuntu/pool/main/b/binutils/libctf-nobfd0_2.42-4ubuntu2_amd64.deb", "sha256": "f45396b6fecdfa94da09e057004b75801241db948ddb7c6d831cac0f58632549", "size": 97106},
    {"name": "libctf0", "url": "https://archive.ubuntu.com/ubuntu/pool/main/b/binutils/libctf0_2.42-4ubuntu2_amd64.deb", "sha256": "3497c775d5d72c4e1cb47f54b0ced6343a25818a6571408caa398b61f4fa74e8", "size": 94548},
    {"name": "libelf-dev", "url": "https://archive.ubuntu.com/ubuntu/pool/main/e/elfutils/libelf-dev_0.190-1.1build4_amd64.deb", "sha256": "540ef7d433b642c9333374e9580dd3cc21b1ef9532787d994998b5131ef82ea4", "size": 68546},
    {"name": "libelf1t64", "url": "https://archive.ubuntu.com/ubuntu/pool/main/e/elfutils/libelf1t64_0.190-1.1build4_amd64.deb", "sha256": "b277e52769302778bd052376ac6687b52954b6605dd5f781bff8631e3504d58f", "size": 57594},
    {"name": "libgcc-13-dev", "url": "https://archive.ubuntu.com/ubuntu/pool/main/g/gcc-13/libgcc-13-dev_13.2.0-23ubuntu4_amd64.deb", "sha256": "d36c9acb969dd37fdc0496120715d8bba67a5cc43a0c2569717314e6ad80020c", "size": 2687706},
    {"name": "libgcc-s1", "url": "https://archive.ubuntu.com/ubuntu/pool/main/g/gcc-14/libgcc-s1_14-20240412-0ubuntu1_amd64.deb", "sha256": "a39efdcaa2245f026dc3254ce14fcff255fc430a17064632b6ba7c5da974a912", "size": 78484},
    {"name": "libisl23", "url": "https://archive.ubuntu.com/ubuntu/pool/main/i/isl/libisl23_0.26-3build1_amd64.deb", "sha256": "24b1aa0e1772080fd23df7bed10aadcbbe16b3181b77d3a013c14dfaf9848541", "size": 679596},
    {"name": "libjansson4", "url": "https://archive.ubuntu.com/ubuntu/pool/main/j/jansson/libjansson4_2.14-2build2_amd64.deb", "sha256": "0cf79113f5d193ce9af2be2ff4b2c3b30dd4e55a0b6c47f7d28f6c849ff3aa60", "size": 32830},
    {"name": "libmpc3", "url": "https://archive.ubuntu.com/ubuntu/pool/main/m/mpclib3/libmpc3_1.3.1-1build1_amd64.deb", "sha256": "34af1193734f40723c7fc03d855d98c107d8b62bd2fa17dae8b09d2369cdd45e", "size": 54520},
    {"name": "libmpfr6", "url": "https://archive.ubuntu.com/ubuntu/pool/main/m/mpfr4/libmpfr6_4.2.1-1build1_amd64.deb", "sha256": "a25c2f5f123829ab144f31ddb22f4363b7206eb21bf821bfbecca5753ccfc6be", "size": 355358},
    {"name": "libreadline8t64", "url": "https://archive.ubuntu.com/ubuntu/pool/main/r/readline/libreadline8t64_8.2-4build1_amd64.deb", "sha256": "563977a16df03b611f5239cc1e9a0426e86479fcc616b5c9e200ea32063119e5", "size": 152856},
    {"name": "libsframe1", "url": "https://archive.ubuntu.com/ubuntu/pool/main/b/binutils/libsframe1_2.42-4ubuntu2_amd64.deb", "sha256": "0b8d3e9338b2d47a523532463e341962edd1e669fb1760f12d82d7a68b33096a", "size": 14790},
    {"name": "libssl-dev", "url": "https://archive.ubuntu.com/ubuntu/pool/main/o/openssl/libssl-dev_3.0.13-0ubuntu3_amd64.deb", "sha256": "7135fe0e6a78b15fe4e30660765b67887ae33b36a7902293c2d7fddc09e13397", "size": 2406170},
    {"name": "libssl3t64", "url": "https://archive.ubuntu.com/ubuntu/pool/main/o/openssl/libssl3t64_3.0.13-0ubuntu3_amd64.deb", "sha256": "6cde53feabd28f26586a4db2ffb9fc84e7b0598aee15b33bee907b6392a92d24", "size": 1936306},
    {"name": "libzstd-dev", "url": "https://archive.ubuntu.com/ubuntu/pool/main/libz/libzstd/libzstd-dev_1.5.5+dfsg2-2build1_amd64.deb", "sha256": "2692254b78b0beeb284cda9bd34883ba470881475bc7c0eefbef479404bcfd23", "size": 363838},
    {"name": "libzstd1", "url": "https://archive.ubuntu.com/ubuntu/pool/main/libz/libzstd/libzstd1_1.5.5+dfsg2-2build1_amd64.deb", "sha256": "4dcc3ba9606a5837a55248d08162a5b426dd621f75c0eb24d86409e0d0e71d52", "size": 299490},
    {"name": "linux-libc-dev", "url": "https://archive.ubuntu.com/ubuntu/pool/main/l/linux/linux-libc-dev_6.8.0-31.31_amd64.deb", "sha256": "21c631ba4da3d38d92a133e28a8a14278e1e00174ed135a20661d1e532e05ca5", "size": 1597672},
    {"name": "m4", "url": "https://archive.ubuntu.com/ubuntu/pool/main/m/m4/m4_1.4.19-4build1_amd64.deb", "sha256": "30ea715845a1863abd55d11e47ab91513130bf347852d4cdeae69e9d98fa795c", "size": 243640},
    {"name": "make", "url": "https://archive.ubuntu.com/ubuntu/pool/main/m/make-dfsg/make_4.3-4.1build2_amd64.deb", "sha256": "1fe6a815b56c7b6e9ce4086a363f09444bbd0a0d30e230c453d0b78e44b57a99", "size": 179752},
    {"name": "readline-common", "url": "https://archive.ubuntu.com/ubuntu/pool/main/r/readline/readline-common_8.2-4build1_all.deb", "sha256": "879bfd7f8a9bc4c0f7cdc777cdd8bc6de5f8c4a2ac80c060322a1b22f13504bb", "size": 56484},
    {"name": "zlib1g", "url": "https://archive.ubuntu.com/ubuntu/pool/main/z/zlib/zlib1g_1.3.dfsg-3.1ubuntu2_amd64.deb", "sha256": "0b93d16d7498f092fa3070fbbad28cdbc6b3d640f1a7681b96fc37f20d1219f1", "size": 62784},
    {"name": "zlib1g-dev", "url": "https://archive.ubuntu.com/ubuntu/pool/main/z/zlib/zlib1g-dev_1.3.dfsg-3.1ubuntu2_amd64.deb", "sha256": "7360405fbf49e35dca2f7a4ebeac7d4fe5fe3b2db99adac70e11e104f53b2642", "size": 894096},
]

# The libraries of TOOLCHAIN that the build host does not have, which the toolchain's programs load
# from a directory of their own (`LD_LIBRARY_PATH`).
TOOLCHAIN_LIBS = [
    "libbinutils",
    "libctf-nobfd0",
    "libctf0",
    "libelf1t64",
    "libisl23",
    "libjansson4",
    "libmpc3",
    "libmpfr6",
    "libreadline8t64",
    "libsframe1",
    "readline-common",
]

# e2fsprogs: mkfs.ext4 -d, debugfs and e2fsck, which make and check rootfs.ext4 without root.
E2FSPROGS = [
    {"name": "e2fsprogs", "url": "https://archive.ubuntu.com/ubuntu/pool/main/e/e2fsprogs/e2fsprogs_1.47.0-2.4~exp1ubuntu4_amd64.deb", "sha256": "bc3f351b5a45ae2278d2baa81ae1f4e690260ed8b8c870c8a8f5f4f97d36a8ad", "size": 600734},
    {"name": "libcom-err2", "url": "https://archive.ubuntu.com/ubuntu/pool/main/e/e2fsprogs/libcom-err2_1.47.0-2.4~exp1ubuntu4_amd64.deb", "sha256": "c95d59cad331f88ddffa3a85f1119bac98dd956916af642c60dd66a485ee97df", "size": 22808},
    {"name": "libext2fs2t64", "url": "https://archive.ubuntu.com/ubuntu/pool/main/e/e2fsprogs/libext2fs2t64_1.47.0-2.4~exp1ubuntu4_amd64.deb", "sha256": "73abd544076b5959eb387a42a70c781a94d64364e961e72949456104f3d8d084", "size": 221550},
    {"name": "libss2", "url": "https://archive.ubuntu.com/ubuntu/pool/main/e/e2fsprogs/libss2_1.47.0-2.4~exp1ubuntu4_amd64.deb", "sha256": "8f92822ee17d280c721012491bc3a06cddbfb933febdeb816edd203562da65b3", "size": 17038},
    {"name": "logsave", "url": "https://archive.ubuntu.com/ubuntu/pool/main/e/e2fsprogs/logsave_1.47.0-2.4~exp1ubuntu4_amd64.deb", "sha256": "ea447754ca3df92f0d743cbf458ef68928f31e53eebb1a7c4f598799e6a22cb3", "size": 22518},
]

# What the image installs over its base: crun, and the library it needs that the base lacks
# (libseccomp2 and libcap2 are in the base).
ROOT = [
    {"name": "crun", "url": "https://archive.ubuntu.com/ubuntu/pool/universe/c/crun/crun_1.14.1-1_amd64.deb", "sha256": "2263368dabe3d126189dffd9da7cc31159d8766c9a9a2e3ca8231ad3fcc11109", "size": 405538},
    {"name": "libyajl2", "url": "https://archive.ubuntu.com/ubuntu/pool/main/y/yajl/libyajl2_2.1.0-5build1_amd64.deb", "sha256": "faa268c632f7d2931509cf7b8b7ddd810aa775adc26ead88ea158e2ede5208f8", "size": 20202},
]
