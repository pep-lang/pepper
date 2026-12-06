# Calling Pepper from C (`--lib static|shared`), link-time optimization
# (`--lto`) and the CPU the `-m` options choose: each kind of library is
# built, a C program compiled against it with the clang the compiler links
# with, and run.

import compiler.codegen;
import compress;
import [SourceText, render_all] from compiler.diagnostic;
import compiler.driver;
import compiler.incremental;
import [Directory, File, Path] from io;
import compiler.link;
import llvm;
import os;
import process;
import compiler.sema;
import [TempFolder] from testing;
import [Utf8] from text;

# A library that exercises each kind of value that crosses to C: numbers,
# `bool`, a C function pointer, a `String` in both directions, a struct
# handle in both directions, and a module-scope variable whose initializer
# must have run.
const _LIBRARY = "import async;\n\nconst freed = async.Atomic<int>(0);\nconst started = async.Atomic<int>(7);\n\n[ThreadLocal]\nvar adds: int = 0;\n\nstruct Counter {\n    var count: int;\n\n    construct(this.count = 0) {}\n\n    destruct {\n        freed.fetch_add(1);\n    }\n}\n\n[Export]\nadd(a: int, b: int): int {\n    adds += 1;\n    return a + b;\n}\n\n[Export(name = \"counter_new\")]\nmake_counter(start: int): Counter {\n    return Counter(start);\n}\n\n[Export]\ncounter_increment(counter: Counter): int {\n    counter.count += 1;\n    return counter.count;\n}\n\n[Export]\nfreed_count(): int {\n    return freed.load();\n}\n\n[Export]\nstarted_value(): int {\n    return started.load();\n}\n\n[Export]\nis_even(n: long): bool {\n    return n % 2 == 0;\n}\n\n[Export]\nscale(x: double, factor: float): double {\n    return x * factor;\n}\n\n[Export]\nnarrow(x: short): short {\n    return x;\n}\n\n[Export]\napply(f: extern (int) => int, x: int): int {\n    return f(x);\n}\n\n[Export]\nshout(text: String, times: int): String {\n    var out = \"\";\n    for (var i in 0..times) {\n        out += text.upper();\n    }\n    return out + \"!\";\n}\n\n[Export]\nlive_allocations(): long {\n    return _pep_live_allocs();\n}\n";

const _PROGRAM = "#include <stdio.h>\n#include <string.h>\n#include \"counter.h\"\n\nstatic int32_t twice(int32_t x) { return 2 * x; }\n\nint main(void) {\n    int64_t live = live_allocations();\n    char* shouted = shout(\"h\\xc3\\xa9\", 3, 2);\n    char* empty = shout(NULL, 0, 1);\n    printf(\"%s %s %d\\n\", shouted, empty, (int)strlen(shouted));\n    pepper_string_free(shouted);\n    pepper_string_free(empty);\n    Counter* counter = counter_new(10);\n    counter_increment(counter);\n    int32_t count = counter_increment(counter);\n    counter_retain(counter);\n    counter_release(counter);\n    int32_t freed_before = freed_count();\n    counter_release(counter);\n    printf(\"%d %d %d %d %d %d %d %g %d %d\\n\", add(2, 3), count, freed_before, freed_count(), started_value(),\n           is_even(4), is_even(7), scale(1.5, 2.0f), narrow(-3), apply(twice, 21));\n    printf(\"leaked %d\\n\", (int)(live_allocations() - live));\n    return 0;\n}\n";

const _EXPECTED = "HéHé! ! 7\n5 12 0 1 7 1 0 3 -3 42\nleaked 0";

# Builds `source`'s `main.pep` in `root` as `options` says, which must
# succeed; with `runtime`, the program uses the runtime.
_build(root: Path, source: String, options: driver.BuildOptions, runtime: bool, target: link.Target = link.Target()) {
    var file = root.join(Path("counter.pep"));
    File.write_text(file, source);
    var setup = link.Setup();
    setup.runtime = runtime;
    setup.target = target;
    var program = link.load_program(file, setup);
    expect_true(program.is_ok());
    options.in_process = true;
    var built = driver.build(program.value(), options);
    if (built.is_err()) {
        print(built.error());
    }
    expect_true(built.is_ok());
}

# Runs `command`, which must succeed, and returns what it printed.
_run(command: process.Command): String {
    command.stdout(process.Stream.Pipe).stderr(process.Stream.Pipe);
    var ran = command.run();
    expect_true(ran.is_ok());
    if (!ran.value().status.success()) {
        print(ran.value().stdout + ran.value().stderr);
    }
    expect_true(ran.value().status.success());
    return ran.value().stdout.trim();
}

# The symbols the index of the archive `archive` names: each is
# NUL-terminated there, so this is every NUL-separated piece of its bytes,
# without the leading `_` Mach-O adds when `apple`.
_archive_names(archive: Path, apple: bool): HashSet<String> {
    var names = HashSet<String>();
    for (var name in Utf8.decode_lossy(File.read_bytes(archive).value()).split("\x00")) {
        names.insert(apple and name.starts_with("_") ? name.substr_bytes(1, name.size - 1) : name);
    }
    return names;
}

# Compiles `_PROGRAM` in `root` against the library there with `link`
# arguments, runs it, and returns what it printed.
_run_program(root: Path, link: String[]): String {
    var main = root.join(Path("main.c"));
    File.write_text(main, _PROGRAM);
    var exe = root.join(Path("main"));
    var clang = process.Command(driver.find_link_driver().value().to_string());
    clang.argument(main.to_string()).argument($"-I{root}");
    for (var argument in link) {
        clang.argument(argument);
    }
    clang.argument("-o").argument(exe.to_string());
    _run(clang);
    return _run(process.Command(exe.to_string()));
}

# A static library, then a shared one, of `_LIBRARY` (sharing the build
# cache, so the runtime compiles once), each called from C on Linux.
[Test]
c_programs_call_a_static_and_a_shared_library() {
    if (link.Target().os != "linux") {
        return;
    }
    var folder = TempFolder("c_library");
    var root = folder.path;
    var host = link.Target();
    # Static: the archive, with the header naming what links with it.
    var archive = root.join(Path(driver.library_file_name(driver.LibraryKind.Static, "counter", host)));
    expect_equal(archive.file_name().value(), "libcounter.a");
    var options = driver.BuildOptions(archive, root.join(Path("build")));
    options.library = Optional<driver.LibraryKind>.Value(driver.LibraryKind.Static);
    options.cache = Optional<incremental.Cache>.Value(incremental.Cache(root.join(Path("cache"))));
    _build(root, _LIBRARY, options, true);
    var header = File.read_to_string(root.join(Path("counter.h"))).value();
    expect_true(header.contains("Counter* counter_new(int32_t start);"));
    expect_true(header.contains("#ifndef COUNTER_H"));
    var link_with = [archive.to_string()];
    for (var line in header.lines()) {
        var prefix = "/* Link the static library with: ";
        if (line.starts_with(prefix)) {
            var flags = line.substr_bytes(prefix.size, line.size - prefix.size - 3);
            link_with.append_all(flags.split(" "));
        }
    }
    expect_true(link_with.contains("-lm"));
    expect_equal(_run_program(root, link_with), _EXPECTED);
    # Shared: the same exports, found on the program's run path.
    var shared = root.join(Path(driver.library_file_name(driver.LibraryKind.Shared, "counter", host)));
    expect_equal(shared.file_name().value(), "libcounter.so");
    options = driver.BuildOptions(shared, root.join(Path("build")));
    options.library = Optional<driver.LibraryKind>.Value(driver.LibraryKind.Shared);
    options.cache = Optional<incremental.Cache>.Value(incremental.Cache(root.join(Path("cache"))));
    _build(root, _LIBRARY, options, true);
    # Linked by its file name, which is its `soname`.
    var dynamic = _run(process.Command("readelf").argument("-d").argument(shared.to_string()));
    expect_true(dynamic.contains("Library soname: [libcounter.so]"));
    # Its thread-locals (`adds`, the runtime's) stay initial-exec on Linux,
    # which is faster, so it uses static TLS (only Android's libraries are
    # general-dynamic: pepper#246).
    expect_true(dynamic.contains("STATIC_TLS"));
    File.remove(archive);
    expect_equal(_run_program(root, [shared.to_string(), $"-Wl,-rpath,{root}"]), _EXPECTED);
}

[Test]
header_declares_exports_and_handles() {
    var (state, _) = _checked(_LIBRARY);
    expect_equal(
        sema.header_declarations(state.exports, state.enum_representations),
        "/* Opaque handles to Pepper objects. A handle a function returns is one\n * reference, which the caller releases; a handle passed in stays the\n * caller's. */\ntypedef struct Counter Counter;\n\nvoid counter_retain(Counter* handle);\nvoid counter_release(Counter* handle);\n\n/* A string a function returns is a NUL-terminated UTF-8 copy, which the\n * caller frees with this. */\nvoid pepper_string_free(char* text);\n\nint32_t add(int32_t a, int32_t b);\nint32_t apply(int32_t (*f)(int32_t), int32_t x);\nint32_t counter_increment(Counter* counter);\nCounter* counter_new(int32_t start);\nint32_t freed_count(void);\nbool is_even(int64_t n);\nint64_t live_allocations(void);\nint16_t narrow(int16_t x);\ndouble scale(double x, float factor);\nchar* shout(const char* text, size_t text_size, int32_t times);\nint32_t started_value(void);\n"
    );
    var text = sema.header("counter.h", "int32_t add(int32_t a, int32_t b);\n", ["m"]);
    expect_true(
        text.starts_with(
            "/* counter.h: generated by the Pepper compiler. Do not edit. */\n/* Link the static library with: -lm */\n#ifndef COUNTER_H\n#define COUNTER_H\n"
        )
    );
    expect_true(text.ends_with("#endif /* COUNTER_H */\n"));
}

# A `[Value]` struct an export passes by value is a C struct of the same
# fields in the header, after the structs its fields hold (#384).
[Test]
header_declares_value_structs() {
    var (
        state,
        _
    ) = _checked(
        "[Value]\nstruct Point {\n    var x: int;\n    var y: int;\n}\n\n[Value]\nstruct Segment {\n    var from: Point;\n    var to: Point;\n    var width: float;\n}\n\n[Export]\nlength_squared(s: Segment): long {\n    return 0;\n}\n\n[Export]\norigin(): Point {\n    return Point();\n}\n"
    );
    expect_equal(
        sema.header_declarations(state.exports, state.enum_representations),
        "/* Structs passed by value, laid out as the Pepper [Value] structs. */\ntypedef struct Point {\n    int32_t x;\n    int32_t y;\n} Point;\ntypedef struct Segment {\n    Point from;\n    Point to;\n    float width;\n} Segment;\n\nint64_t length_squared(Segment s);\nPoint origin(void);\n"
    );
}

# The checked state of `source`, the library `counter.pep` in a new
# folder, and the program's sources, to render its errors with; with
# `runtime`, the program uses the runtime.
_checked(source: String, runtime: bool = true): (sema.PassState, SourceText[]) {
    var folder = TempFolder("bindings");
    var file = folder.path.join(Path("counter.pep"));
    File.write_text(file, source);
    var setup = link.Setup();
    setup.runtime = runtime;
    var program = link.load_program(file, setup);
    expect_true(program.is_ok());
    var module = sema.merge(program.value());
    expect_true(module.is_ok());
    var state = sema.run_passes(module.value(), program.value().target, program.value().sources());
    expect_true(state.is_ok());
    return (state.value(), program.value().sources());
}

# `--bindings swift`: a wrapper for each export over the C module, a class
# for each handle, and the module map naming that module.
[Test]
swift_bindings_wrap_each_export_over_the_c_module() {
    var (state, _) = _checked(_LIBRARY);
    var swift = driver.swift_bindings("counter", state.exports, state.enum_representations);
    expect_true(swift.is_ok());
    var text = swift.value();
    expect_true(text.starts_with("// counter.swift: generated by the Pepper compiler. Do not edit.\n"));
    expect_true(text.contains("\nimport Ccounter\n"));
    expect_true(
        text.contains(
            "public final class Counter {\n    let handle: OpaquePointer\n\n    init(owning handle: OpaquePointer) {\n        self.handle = handle\n    }\n\n    deinit {\n        Ccounter.counter_release(handle)\n    }\n}\n"
        )
    );
    expect_true(
        text.contains(
            "@discardableResult\npublic func `counterNew`(_ `start`: Int32) -> Counter {\n    return Counter(owning: Ccounter.counter_new(`start`)!)\n}\n"
        )
    );
    expect_true(
        text.contains(
            "@discardableResult\npublic func `counterIncrement`(_ `counter`: Counter) -> Int32 {\n    return Ccounter.counter_increment(`counter`.handle)\n}\n"
        )
    );
    expect_true(
        text.contains(
            "@discardableResult\npublic func `shout`(_ `text`: String, _ `times`: Int32) -> String {\n    let s0 = `text`.utf8CString\n    let result = s0.withUnsafeBufferPointer { b0 in Ccounter.shout(b0.baseAddress, b0.count - 1, `times`) }!\n    defer { Ccounter.pepper_string_free(result) }\n    return String(cString: result)\n}\n"
        )
    );
    expect_true(
        text.contains("public func `apply`(_ `f`: (@convention(c) (Int32) -> Int32)?, _ `x`: Int32) -> Int32 {\n")
    );
    expect_true(text.contains("public func `isEven`(_ `n`: Int64) -> Bool {\n"));
    expect_true(text.contains("public func `scale`(_ `x`: Double, _ `factor`: Float) -> Double {\n"));
    expect_true(text.contains("public func `narrow`(_ `x`: Int16) -> Int16 {\n"));
    var files = driver.binding_files(driver.BindingsKind.Swift, "counter", state.exports, state.enum_representations);
    expect_equal(
        ", ".join(driver.binding_file_names(driver.BindingsKind.Swift, "counter")), "counter.swift, module.modulemap"
    );
    expect_equal(Utf8.decode_lossy(files.value()[1]), "module Ccounter {\n    header \"counter.h\"\n    export *\n}\n");
}

# `--bindings java`: the JNI functions of each export and handle, and a
# jar of their classes.
[Test]
java_bindings_write_jni_functions_and_classes() {
    var (state, _) = _checked(_LIBRARY.replace("[Export]\napply", "apply"));
    var java = driver.java_bindings("demo", state.exports, state.enum_representations);
    expect_true(java.is_ok());
    var (jar, glue) = java.value();
    expect_true(glue.contains("#include \"demo.h\"\n"));
    expect_true(
        glue.contains(
            "JNIEXPORT jstring JNICALL Java_pepper_demo_Demo_shout(JNIEnv* env, jclass type, jstring p0, jint p1) {\n    size_t size0;\n    char* text0 = pepper_jni_utf8(env, p0, &size0);\n    if (!text0) {\n        return 0;\n    }\n    char* result = shout(text0, size0, (int32_t)p1);\n    free(text0);\n    jstring out = pepper_jni_string(env, result);\n    pepper_string_free(result);\n    return out;\n}\n"
        )
    );
    expect_true(
        glue.contains(
            "JNIEXPORT jint JNICALL Java_pepper_demo_Demo_counterIncrement(JNIEnv* env, jclass type, jobject p0) {\n    Counter* handle0 = pepper_jni_handle(env, p0);\n    if (!handle0) {\n        return 0;\n    }\n    jint out = (jint)counter_increment(handle0);\n    return out;\n}\n"
        )
    );
    expect_true(
        glue.contains(
            "JNIEXPORT jobject JNICALL Java_pepper_demo_Demo_counterNew(JNIEnv* env, jclass type, jint p0) {\n"
        )
    );
    expect_true(
        glue.contains("JNIEXPORT jboolean JNICALL Java_pepper_demo_Demo_isEven(JNIEnv* env, jclass type, jlong p0) {\n")
    );
    expect_true(glue.contains("JNIEXPORT void JNICALL Java_pepper_demo_Counter_close(JNIEnv* env, jobject self) {\n"));
    # The jar's classes: each a class file, named in the zip.
    var listed = Utf8.decode_lossy(jar);
    expect_true(listed.contains("pepper/demo/Demo.class"));
    expect_true(listed.contains("pepper/demo/Counter.class"));
    expect_true(listed.contains("(Ljava/lang/String;I)Ljava/lang/String;"));
    expect_true(listed.contains("java/lang/AutoCloseable"));
    expect_equal(_u32_at(jar, 0), 0x04034b50);
    # The library `counter`'s class would be `Counter`, as the struct's is.
    var named = driver.java_bindings("counter", state.exports, state.enum_representations);
    expect_true(named.error().message.starts_with("cannot bind 'counter_increment' to Java: its struct 'Counter'"));
    _check_with_jdk(state, jar, glue);
    expect_equal(driver.camel_case("count_words"), "countWords");
    expect_equal(driver.camel_case("_next"), "next");
    expect_equal(driver.camel_case("_"), "_");
}

# With a JDK (`JAVA_HOME`, which CI's runners set), the JNI functions of
# `glue` compile against its `jni.h`, and `javac` compiles a class calling
# `jar`'s classes; without one there is nothing to check them with.
_check_with_jdk(state: sema.PassState, jar: u8[], glue: String) {
    var home = os.environment("JAVA_HOME");
    if (!home.is_value()) {
        return;
    }
    var folder = TempFolder("jni");
    var declarations = sema.header_declarations(state.exports, state.enum_representations);
    File.write_text(folder.path.join(Path("demo.h")), sema.header("demo.h", declarations, Array<String>()));
    var source = folder.path.join(Path("demo_jni.c"));
    File.write_text(source, glue);
    var system = os.system_os() == os.OperatingSystem.Windows ?
        "win32" :
        (os.system_os() == os.OperatingSystem.Mac ? "darwin" : "linux");
    var include = Path(home.value()).join(Path("include"));
    _run(
        process.Command(
            driver.find_link_driver().value().to_string()
        ).arguments(
            ["-fsyntax-only", "-Wall", "-Werror", $"-I{include}", $"-I{include.join(Path(system))}", source.to_string()]
        )
    );
    var classes = folder.path.join(Path("demo.jar"));
    File.write_bytes(classes, jar);
    var user = folder.path.join(Path("Use.java"));
    File.write_text(
        user,
        "import pepper.demo.Counter;\nimport pepper.demo.Demo;\n\nclass Use {\n    static String call() {\n        try (Counter counter = Demo.counterNew(1)) {\n            return Demo.shout(\"x\", Demo.counterIncrement(counter)) + Demo.isEven(2L);\n        }\n    }\n}\n"
    );
    var javac = Path(home.value()).join(Path("bin")).join(Path("javac"));
    _run(
        process.Command(
            javac.to_string()
        ).arguments(["-classpath", classes.to_string(), "-d", folder.path.to_string(), user.to_string()])
    );
}

# What Java cannot call is an error at the export: a C function pointer, a
# Java keyword, a struct named as the library's class; and in either
# language, two exports with one name.
[Test]
bindings_reject_what_they_cannot_name_or_pass() {
    var (state, sources) = _checked(_LIBRARY);
    var java = driver.java_bindings("demo", state.exports, state.enum_representations);
    expect_true(java.is_err());
    expect_true(
        render_all(
            [java.error()], sources
        ).contains("counter.pep:62:10: error: cannot bind 'apply' to Java: JNI cannot pass 'extern (int) => int'")
    );
    var (keyword, keyword_sources) = _checked("[Export(name = \"native\")]\nf(): int {\n    return 1;\n}\n", false);
    var refused = driver.java_bindings("demo", keyword.exports, keyword.enum_representations);
    expect_true(
        render_all(
            [refused.error()], keyword_sources
        ).contains("counter.pep:2:1: error: cannot bind 'native' to Java: 'native' is a Java keyword")
    );
    var (
        twice,
        twice_sources
    ) = _checked(
        "[Export]\nfoo_bar(): int {\n    return 1;\n}\n\n[Export]\nfooBar(): int {\n    return 2;\n}\n", false
    );
    var swift = driver.swift_bindings("demo", twice.exports, twice.enum_representations);
    expect_true(
        render_all(
            [swift.error()], twice_sources
        ).contains("counter.pep:2:1: error: cannot bind 'foo_bar' to Swift as 'fooBar': so is 'fooBar'")
    );
}

# A `[Link(path = ...)]` folder is relative to the file declaring the
# extern, and on Windows loses the `\\?\` prefix the runtime's files are
# named with, which the linker's `-L` does not read.
[Test]
link_folders_are_relative_to_their_file() {
    var folder = TempFolder("link_path");
    var file = folder.path.join(Path("main.pep"));
    File.write_text(
        file, "[Link(\"probe\", path = \"vendor/lib\")]\nextern int probe();\nmain(): int {\n    return 0;\n}\n"
    );
    var named = file;
    if (os.system_os() == os.OperatingSystem.Windows) {
        named = Path("\\\\?\\" + file.to_string());
    }
    var setup = link.Setup();
    setup.runtime = false;
    var program = link.load_program(named, setup).value();
    var module = sema.merge(program).value();
    var (libraries, dirs) = driver.link_inputs(module, program);
    expect_equal(libraries.count, 1 as ulong);
    expect_equal(libraries[0], "probe");
    expect_equal(dirs.count, 1 as ulong);
    expect_equal(dirs[0].to_string(), folder.path.join(Path("vendor/lib")).to_string());
}

# A library's file and header names on each platform.
[Test]
names_libraries_and_headers_as_each_platform_does() {
    var linux = link.Target.parse("x86_64-unknown-linux-gnu").value();
    var mac = link.Target.parse("aarch64-apple-darwin").value();
    var windows = link.Target.parse("x86_64-pc-windows-msvc").value();
    expect_equal(driver.library_file_name(driver.LibraryKind.Static, "foo", linux), "libfoo.a");
    expect_equal(driver.library_file_name(driver.LibraryKind.Shared, "foo", linux), "libfoo.so");
    expect_equal(driver.library_file_name(driver.LibraryKind.Shared, "foo", mac), "libfoo.dylib");
    expect_equal(driver.library_file_name(driver.LibraryKind.Static, "foo", windows), "foo.lib");
    expect_equal(driver.library_file_name(driver.LibraryKind.Shared, "foo", windows), "foo.dll");
    expect_equal(
        driver.header_path(Path("out/libfoo.a"), linux).to_string(), Path("out").join(Path("foo.h")).to_string()
    );
    expect_equal(driver.header_path(Path("libfoo.so"), linux).to_string(), "foo.h");
    expect_equal(driver.header_path(Path("bar.dll"), windows).to_string(), "bar.h");
    expect_equal(driver.header_path(Path("libbar.lib"), windows).to_string(), "libbar.h");
    expect_equal(driver.library_file_name(driver.LibraryKind.Aar, "foo", linux), "foo.aar");
    expect_equal(driver.android_abi("aarch64-linux-android"), "arm64-v8a");
    expect_equal(driver.android_abi("x86_64-linux-android"), "x86_64");
}

# `--lib aar`'s zip: a local header and the data for each entry, then the
# central directory the end record points to; and OpenSSL's license beside
# an Android library only while it links `ssl`.
[Test]
writes_an_aar_zip_and_the_openssl_license() {
    var zip = driver.zip_stored([("a.txt", "hi".bytes()), ("res/", Array<u8>())]);
    expect_equal(_u32_at(zip, 0), 0x04034b50);
    expect_equal(_u32_at(zip, 14), compress.Crc32.of("hi".bytes()) as ulong);
    expect_equal(Utf8.decode_lossy(zip.slice(30, 35).to_array()), "a.txt");
    var end = zip.count - 22;
    expect_equal(_u32_at(zip, end), 0x06054b50);
    expect_equal(_u32_at(zip, end + 8) & 0xffff, 2);
    var central = _u32_at(zip, end + 16);
    expect_equal(_u32_at(zip, central), 0x02014b50);
    expect_equal(central + _u32_at(zip, end + 12), end);
    expect_equal(driver.zip_stored(Array<(String, u8[])>()).count, 22);

    var folder = TempFolder("aar_license");
    var android = folder.path.join(Path("runtime")).join(Path("tls")).join(Path("android"));
    Directory.create_all(android);
    File.write_text(android.join(Path("LICENSE.txt")), "Apache");
    var library = folder.path.join(Path("libx.so"));
    var placed = folder.path.join(Path(driver.OPENSSL_LICENSE));
    var runtime = Optional<Path>.Value(folder.path.join(Path("runtime")));
    expect_true(driver.place_openssl_license(library, ["ssl", "crypto"], runtime).is_ok());
    expect_equal(File.read_to_string(placed).value(), "Apache");
    expect_true(driver.place_openssl_license(library, ["m"], runtime).is_ok());
    expect_false(placed.exists());
    # An OpenSSL of the program's own, with no toolchain license: no error.
    var bare = Optional<Path>.Value(folder.path.join(Path("bare")));
    expect_true(driver.place_openssl_license(library, ["ssl"], bare).is_ok());
    expect_false(placed.exists());
}

# The little-endian 32-bit number at `at`.
_u32_at(bytes: u8[], at: ulong): ulong {
    return (bytes[at] as ulong)
        | ((bytes[at + 1] as ulong) << 8)
        | ((bytes[at + 2] as ulong) << 16)
        | ((bytes[at + 3] as ulong) << 24);
}

const _NO_RUNTIME_LIBRARY = "[Export]\nadd(a: int, b: int): int {\n    return a + b;\n}\n[Export]\ntimes(a: int, b: int): int {\n    return a * b;\n}\n";

# The archive's index, as `llvm-nm --print-armap` reads it: each symbol
# and the member defining it; empty without llvm-nm.
_archive_map(archive: Path): String {
    var nm = driver.find_llvm_tool("llvm-nm", driver.find_link_driver().value());
    if (!nm.is_value()) {
        return "";
    }
    return _run(process.Command(nm.value().to_string()).argument("--print-armap").argument(archive.to_string()));
}

# A static library for another platform needs no system root: the
# compiler writes the archive in its format, with the index of its
# members' symbols, which the platform's linkers and LLVM's tools read.
[Test]
writes_each_platforms_archive_with_its_index() {
    var folder = TempFolder("c_archives");
    var root = folder.path;
    for (var (
        triple,
        file,
        add
    ) in [
        ("x86_64-unknown-linux-gnu", "libadd.a", "add"),
        ("aarch64-linux-android", "libadd.a", "add"),
        ("aarch64-apple-darwin", "libadd.a", "_add"),
        ("aarch64-apple-ios", "libadd.a", "_add"),
        ("x86_64-pc-windows-msvc", "add.lib", "add"),
        ("aarch64-pc-windows-msvc", "add.lib", "add")
    ]) {
        var target = link.Target.parse(triple).value();
        expect_equal(driver.library_file_name(driver.LibraryKind.Static, "add", target), file);
        var dir = root.join(Path(triple));
        Directory.create_all(dir);
        var archive = dir.join(Path(file));
        var options = driver.BuildOptions(archive, dir.join(Path("build")));
        options.library = Optional<driver.LibraryKind>.Value(driver.LibraryKind.Static);
        _build(dir, _NO_RUNTIME_LIBRARY, options, false, target);
        var bytes = File.read_bytes(archive).value();
        expect_true(bytes.count > 8);
        expect_true(
            File.read_to_string(dir.join(Path("add.h"))).value().contains("int32_t times(int32_t a, int32_t b);")
        );
        var map = _archive_map(archive);
        if (!map.is_empty) {
            if (!map.contains($"{add} in ")) {
                print($"{triple}: {map}");
            }
            expect_true(map.contains($"{add} in "));
        }
    }
}

# The runtime's own `[Export]` (runtime/mobile.pep), whose body the passes
# hold in the stash, reaches an Android library's header, and only
# Android's.
[Test]
exports_the_runtimes_app_directories_on_android() {
    var folder = TempFolder("c_runtime_export");
    for (var (triple, file) in [("aarch64-linux-android", "libadd.a"), ("aarch64-apple-ios", "libadd.a")]) {
        var target = link.Target.parse(triple).value();
        var dir = folder.path.join(Path(triple));
        Directory.create_all(dir);
        var options = driver.BuildOptions(dir.join(Path(file)), dir.join(Path("build")));
        options.library = Optional<driver.LibraryKind>.Value(driver.LibraryKind.Static);
        _build(dir, _NO_RUNTIME_LIBRARY, options, true, target);
        var header = File.read_to_string(dir.join(Path("add.h"))).value();
        expect_equal(header.contains("void pepper_set_app_directories("), triple.ends_with("android"));
    }
}

# The ELF objects the compiler emits list their definitions, not what they
# use.
[Test]
reads_the_symbols_an_object_defines() {
    var folder = TempFolder("c_symbols");
    var root = folder.path;
    var target = link.Target.parse("x86_64-unknown-linux-gnu").value();
    var archive = root.join(Path("libadd.a"));
    var options = driver.BuildOptions(archive, root.join(Path("build")));
    options.library = Optional<driver.LibraryKind>.Value(driver.LibraryKind.Static);
    _build(
        root,
        "extern int abs(int x);\n[Export]\nmagnitude(x: int): int {\n    return abs(x);\n}\n",
        options,
        false,
        target
    );
    # The GNU index after the magic and its header: a big-endian count,
    # the members' offsets, then the names.
    var bytes = File.read_bytes(archive).value();
    ulong count = 0;
    for (var i in 68..72) {
        count = (count << 8) | (bytes[i] as ulong);
    }
    var names = Array<String>();
    var at = 72 + 4 * count;
    var name = Array<u8>();
    while (names.count < count) {
        if (bytes[at] == 0) {
            names.append(Utf8.decode_lossy(name));
            name = Array<u8>();
        } else {
            name.append(bytes[at]);
        }
        at += 1;
    }
    expect_true(names.contains("magnitude"));
    expect_false(names.contains("abs"));
}

# Two files, one calling the other: with link-time optimization the
# program is optimized as one module, and runs.
[Test]
links_an_optimized_program_as_one_module() {
    var folder = TempFolder("lto");
    var root = folder.path;
    File.write_text(root.join(Path("util.pep")), "export triple(x: int): int {\n    return x * 3;\n}\n");
    File.write_text(root.join(Path("main.pep")), "import \"util\";\nmain(): int {\n    return triple(14) - 42;\n}\n");
    var setup = link.Setup();
    setup.runtime = false;
    setup.import_dirs.append(root);
    for (var cached in [false, true, true]) {
        var program = link.load_program(root.join(Path("main.pep")), setup);
        expect_true(program.is_ok());
        var output = root.join(Path("main"));
        var options = driver.BuildOptions(output, root.join(Path("build")));
        options.opt_level = 2;
        options.lto = true;
        options.in_process = true;
        if (cached) {
            options.cache = Optional<incremental.Cache>.Value(incremental.Cache(root.join(Path("cache"))));
        }
        var built = driver.build(program.value(), options);
        if (built.is_err()) {
            print(built.error());
        }
        expect_true(built.is_ok());
        var ran = process.Command(output.to_string()).spawn();
        expect_true(ran.is_ok() and ran.value().wait().value().success());
        File.remove(output);
    }
    # The cache kept each part as bitcode.
    expect_true(_holds(root.join(Path("cache")), "0.bc"));
}

# A link-once function that only a later part calls survives the link of
# the parts: a compilation unit below defines it, and the one above only
# declares it (`pep-lsp` lost `Array<Expression>.__release` this way).
[Test]
links_a_link_once_function_only_a_later_part_calls() {
    var folder = TempFolder("lto_link_once");
    var context = llvm.Context();
    var i32 = context.int32_type();
    var signature = llvm.Type.function(i32, Array<llvm.Type>());
    var builder = llvm.Builder(context);
    var below = llvm.Module(context, "below");
    var answer = below.add_function("answer", signature);
    answer.set_linkage(llvm.Linkage.LinkOnceOdr);
    builder.position_at_end(context.append_block(answer, "entry"));
    builder.return_value(i32.const_int(42));
    var above = llvm.Module(context, "above");
    var declared = above.add_function("answer", signature);
    var main = above.add_function("main", signature);
    builder.position_at_end(context.append_block(main, "entry"));
    builder.return_value(builder.call(signature, declared, Array<llvm.Value>()));
    # The first part is the one the others link into, which keeps all of
    # its own definitions: the runtime's.
    var parts = [
        folder.path.join(Path("runtime.bc")), folder.path.join(Path("below.bc")), folder.path.join(Path("above.bc"))
    ];
    expect_true(llvm.Module(context, "runtime").write_bitcode(parts[0].to_string()).is_ok());
    expect_true(below.write_bitcode(parts[1].to_string()).is_ok());
    expect_true(above.write_bitcode(parts[2].to_string()).is_ok());
    var linking = llvm.Context();
    var linked = driver.link_parts(linking, parts);
    expect_true(linked.is_ok());
    var function = linked.value().function("answer");
    expect_true(function.is_value() and !function.value().is_declaration());
}

# A link-once function the whole program keeps (a program that links a
# Pepper library is not internalized) stays in its part when only another
# part calls it (a program lost `Error.__last_release` this way).
[Test]
keeps_a_link_once_function_in_its_part_when_only_another_calls_it() {
    var context = llvm.Context();
    var i32 = context.int32_type();
    var signature = llvm.Type.function(i32, Array<llvm.Type>());
    var builder = llvm.Builder(context);
    var ir = llvm.Module(context, "program");
    var answer = ir.add_function("answer", signature);
    answer.set_linkage(llvm.Linkage.LinkOnceOdr);
    builder.position_at_end(context.append_block(answer, "entry"));
    builder.return_value(i32.const_int(42));
    var main = ir.add_function("main", signature);
    builder.position_at_end(context.append_block(main, "entry"));
    builder.return_value(builder.call(signature, answer, Array<llvm.Value>()));
    var partition = driver.split(ir, 2);
    expect_equal(partition.part_of["answer"], 0 as uint);
    expect_equal(partition.part_of["main"], 1 as uint);
    expect_true(codegen.keep_part(ir, partition, 0).is_ok());
    var function = ir.function("answer");
    expect_true(function.is_value() and !function.value().is_declaration());
}

# Whether `dir`, or a folder in it, holds a file named `name`.
_holds(dir: Path, name: String): bool {
    var opened = Directory.open(dir);
    if (opened.is_err()) {
        return false;
    }
    for (var entry in opened.value().entries().value()) {
        if (entry.name == name or (entry.path.is_directory() and _holds(entry.path, name))) {
            return true;
        }
    }
    return false;
}

# The CPU each `-m` option chooses, as clang chooses it.
[Test]
the_cpu_is_clangs_default_unless_an_option_names_one() {
    var x86 = "x86_64-unknown-linux-gnu";
    var arm = "aarch64-unknown-linux-gnu";
    var default = codegen.Cpu.from_options(x86, Array<String>()).value();
    expect_equal(default.name, "x86-64");
    expect_equal(default.tune, "generic");
    expect_equal(default.key(), "x86-64@generic");
    var v3 = codegen.Cpu.from_options(x86, ["arch=x86-64-v3", "no-avx2", "tune=znver4"]).value();
    expect_equal(v3.name, "x86-64-v3");
    expect_equal(v3.features, "-avx2");
    expect_equal(v3.tune, "znver4");
    expect_equal(v3.key(), "x86-64-v3-avx2@znver4");
    var error = codegen.Cpu.from_options(x86, ["cpu=skylake"]).error();
    expect_true(error.starts_with("unsupported option '-mcpu=' for target"));
    var m2 = codegen.Cpu.from_options(arm, ["cpu=apple-m2+nocrypto"]).value();
    expect_equal(m2.name, "apple-m2");
    expect_equal(m2.features, "-crypto");
    var arch = codegen.Cpu.from_options(arm, ["arch=armv8.2-a+crypto"]).value();
    expect_equal(arch.name, "generic");
    expect_equal(arch.features, "+v8.2a,+crypto");
    expect_true(codegen.Cpu.from_options(arm, ["arch=x86-64-v3"]).error().contains("invalid arch name"));
    expect_true(
        codegen.Cpu.from_options("wasm32-wasip1", ["arch=generic"]).error().starts_with("unsupported option '-march='")
    );
    expect_equal(codegen.Cpu.from_options(x86, ["arch="]).error(), "missing value for '-march='");
    expect_equal(codegen.Cpu.from_options(x86, ["foo=bar"]).error(), "unknown argument '-mfoo=bar'");
    var android = codegen.Cpu.from_options("x86_64-linux-android30", ["avx2"]).value();
    expect_equal(android.features, "+sse4.2,+popcnt,+cx16,+avx2");
    var host = llvm.default_triple();
    var native = codegen.Cpu.from_options(host, [host.starts_with("x86_64") ? "arch=native" : "cpu=native"]).value();
    expect_equal(native.name, llvm.host_cpu());
    # `native` names this machine, which another architecture's code
    # cannot run on.
    var other = host.starts_with("x86_64") ? arm : x86;
    expect_true(codegen.Cpu.from_options(other, ["tune=native"]).error().contains("cannot run on"));
}

# The CPU is part of each unit's key, and every function carries it: a
# build for another CPU compiles every unit again.
[Test]
another_cpu_misses_the_cache_and_marks_every_function() {
    var folder = TempFolder("cpu_key");
    var root = folder.path;
    File.write_text(root.join(Path("main.pep")), "[Export]\nanswer(): int {\n    return 42;\n}\n");
    var setup = link.Setup();
    setup.runtime = false;
    var target = link.Target.parse("x86_64-unknown-linux-gnu").value();
    setup.target = target;
    var misses = Array<ulong>();
    for (var machine in [Array<String>(), ["arch=x86-64-v2", "popcnt"], Array<String>()]) {
        var program = link.load_program(root.join(Path("main.pep")), setup);
        expect_true(program.is_ok());
        var options = driver.BuildOptions(root.join(Path("libmain.a")), root.join(Path("build")));
        options.library = Optional<driver.LibraryKind>.Value(driver.LibraryKind.Static);
        options.cpu = Optional<codegen.Cpu>.Value(codegen.Cpu.from_options(target.triple, machine).value());
        options.cache = Optional<incremental.Cache>.Value(incremental.Cache(root.join(Path("cache"))));
        options.in_process = true;
        var built = driver.build(program.value(), options);
        expect_true(built.is_ok());
        misses.append(built.value().misses.count + (built.value().unchanged ? 100 : 0));
    }
    # The first build and the one for x86-64-v2 compile; the third finds
    # the first's objects, and the program they make is the first's.
    expect_true(misses[1] > 0);
    expect_equal(misses[2], 0);
    var ir = codegen.Cpu.from_options("x86_64-unknown-linux-gnu", ["arch=x86-64-v2", "popcnt"]).value();
    expect_equal(ir.key(), "x86-64-v2+popcnt");
}

# Every library carries its identity stamp (#220), and a build refuses a
# Pepper library that does not fit it: here, built with another value of
# a build option.
[Test]
a_library_built_otherwise_is_refused() {
    var folder = TempFolder("stamped_library");
    var root = folder.path;
    var host = link.Target();
    var archive = root.join(Path(driver.library_file_name(driver.LibraryKind.Pepper, "geo", host)));
    var source = root.join(Path("geo.pep"));
    File.write_text(source, "[Export]\nexport geo_area(side: int): int {\n    return side * side;\n}\n");
    var setup = link.Setup();
    setup.target.build_options["LEVEL"] = "1";
    var options = driver.BuildOptions(archive, root.join(Path("build")));
    options.library = Optional<driver.LibraryKind>.Value(driver.LibraryKind.Pepper);
    options.version = "1.2.3";
    options.in_process = true;
    expect_true(driver.build(link.load_program(source, setup).value(), options).is_ok());
    var stamps = link.read_stamps(archive).value();
    expect_equal(stamps.count, 1 as ulong);
    expect_equal(stamps[0].version, "1.2.3");
    expect_equal(stamps[0].abi, link.ABI_VERSION);
    expect_equal(stamps[0].target, $"{host.os} {host.arch}");
    expect_equal(",".join(stamps[0].options), "LEVEL=1");

    var program = root.join(Path("main.pep"));
    File.write_text(
        program, "[Link(\"geo\")]\nextern int geo_area(int side);\n\nmain(): int {\n    return geo_area(3) - 9;\n}\n"
    );
    var other = link.Setup();
    other.target.build_options["LEVEL"] = "2";
    var linking = driver.BuildOptions(root.join(Path("main")), root.join(Path("build2")));
    linking.library_dirs = [root];
    linking.version = "1.2.4";
    linking.in_process = true;
    var refused = driver.build(link.load_program(program, other).value(), linking);
    expect_true(refused.is_err());
    expect_true(
        refused.error().contains(
            $"main.pep:1:7: error: '{archive}' was built by pepper 1.2.3 (ABI {link.ABI_VERSION}) for "
                + host.os
                + " "
                + host.arch
                + "; it defines the build option 'LEVEL' as '1', and this build as '2'; rebuild it with this compiler"
        )
    );
}

# A library's root and loose files are namespaced with its name (#220), so
# a program that declares the same private names, beside a same-named loose
# file, gets no duplicate of them from it; a C host links it as before.
[Test]
a_library_namespaces_its_own_names() {
    var folder = TempFolder("library_names");
    var root = folder.path;
    var host = link.Target();
    var declarations = "struct Point {\n    var x: int = 0;\n\n    construct() {}\n\n    size(): int {\n        return x + 1;\n    }\n}\n\n_seed(): int {\n    return util_value();\n}\n\nconst SEED: int = _seed();\n";
    var library = root.join(Path("geo"));
    var app = root.join(Path("app"));
    Directory.create_all(library);
    Directory.create_all(app);
    for (var dir in [library, app]) {
        File.write_text(dir.join(Path("util.pep")), "export util_value(): int {\n    return 40;\n}\n");
    }
    var source = library.join(Path("geo.pep"));
    File.write_text(
        source,
        "import \"util\";\n\n"
            + declarations
            + "\n[Export]\nexport geo_count(n: int): int {\n    var p = Point();\n    return SEED + n + p.size();\n}\n"
    );
    var setup = link.Setup();
    setup.library = "geo";
    var loaded = link.load_program(source, setup).value();
    expect_equal(loaded.files[0].namespace, "geo/geo");
    var archive = library.join(Path(driver.library_file_name(driver.LibraryKind.Static, "geo", host)));
    var options = driver.BuildOptions(archive, root.join(Path("build")));
    options.library = Optional<driver.LibraryKind>.Value(driver.LibraryKind.Static);
    options.in_process = true;
    expect_true(driver.build(loaded, options).is_ok());
    var names = _archive_names(archive, host.is_apple());
    for (var bare in ["_PPoint", "Point.size", "_P__seed", "_Putil__value_40util"]) {
        expect_false(names.contains(bare));
    }
    expect_true(names.contains("_PPoint_40geo_2fgeo"));
    expect_true(names.contains("_Putil__value_40geo_2futil"));

    # A C host links it.
    var header = File.read_to_string(library.join(Path("geo.h"))).value();
    var c_main = root.join(Path("main.c"));
    File.write_text(
        c_main,
        "#include <stdio.h>\n#include \"geo.h\"\n\nint main(void) {\n    printf(\"%d\\n\", geo_count(1));\n    return 0;\n}\n"
    );
    var exe = root.join(Path(host.os == "windows" ? "c_host.exe" : "c_host"));
    var clang = process.Command(driver.find_link_driver().value().to_string());
    clang.argument(c_main.to_string()).argument($"-I{library}").argument(archive.to_string());
    for (var line in header.lines()) {
        var prefix = "/* Link the static library with: ";
        if (line.starts_with(prefix)) {
            clang.arguments(line.substr_bytes(prefix.size, line.size - prefix.size - 3).split(" "));
        }
    }
    clang.argument("-o").argument(exe.to_string());
    _run(clang);
    expect_equal(_run(process.Command(exe.to_string())), "42");

    # A Pepper program clashes only on the entry symbols each build defines
    # (`__pep_global_init`), which a library for Pepper leaves out (#220).
    var program = app.join(Path("main.pep"));
    File.write_text(
        program,
        "import \"util\";\n\n"
            + declarations
            + "\n[Link(\"geo\")]\nextern int geo_count(int n);\n\nmain(): int {\n    var p = Point();\n    return geo_count(SEED) - p.size();\n}\n"
    );
    var linking = driver.BuildOptions(app.join(Path("main")), root.join(Path("build2")));
    linking.library_dirs = [library];
    linking.in_process = true;
    var built = driver.build(link.load_program(program, link.Setup()).value(), linking);
    # The program, built as an archive the same way, so its names are as a
    # program has them: it defines its own `Point`, `_seed` and `util_value`,
    # and the library none of them (checked on every host, ld64 included).
    var program_archive = root.join(
        Path("names")
    ).join(Path(driver.library_file_name(driver.LibraryKind.Static, "program", host)));
    Directory.create_all(root.join(Path("names")));
    var as_archive = driver.BuildOptions(program_archive, root.join(Path("build3")));
    as_archive.library = Optional<driver.LibraryKind>.Value(driver.LibraryKind.Static);
    as_archive.in_process = true;
    expect_true(driver.build(link.load_program(program, link.Setup()).value(), as_archive).is_ok());
    ulong own = 0;
    for (var name in _archive_names(program_archive, host.is_apple())) {
        if (name.starts_with("_PPoint")
            or name.starts_with("Point.")
            or name.contains("_P__seed")
            or name.contains("_Putil__value")) {
            own += 1;
            expect_false(names.contains(name));
        }
    }
    expect_true(own >= 3);
    # Apple's linker only warns of a duplicate symbol and keeps the first,
    # so there the link succeeds, with one `__pep_global_init` (#220).
    if (host.is_apple()) {
        return;
    }
    expect_true(built.is_err());
    expect_true(built.error().contains("__pep_global_init"));
    for (var name in ["Point", "seed", "util"]) {
        expect_false(built.error().contains(name));
    }
}

# A root in a module folder has the same namespace as a program and as a
# library, but only a library mangles its names, so a library built after
# the program, with the same cache, gets objects of its own (#220).
[Test]
a_library_root_reuses_no_program_objects() {
    var folder = TempFolder("library_cache_identity");
    var root = folder.path;
    var host = link.Target();
    var module = root.join(Path("geo"));
    Directory.create_all(module);
    File.write_text(module.join(Path("module.pep")), "# The geo module.\n");
    var source = module.join(Path("geo.pep"));
    File.write_text(
        source,
        "struct Point {\n    var x: int = 0;\n\n    construct() {}\n}\n\n[Export]\nexport geo_x(): int {\n    return Point().x;\n}\n\nmain(): int {\n    return geo_x();\n}\n"
    );
    var cache = incremental.Cache(root.join(Path("cache")));
    var program = driver.BuildOptions(root.join(Path("main")), root.join(Path("build")));
    program.cache = Optional<incremental.Cache>.Value(cache);
    program.in_process = true;
    expect_true(driver.build(link.load_program(source, link.Setup()).value(), program).is_ok());
    var archive = root.join(Path(driver.library_file_name(driver.LibraryKind.Static, "geo", host)));
    var options = driver.BuildOptions(archive, root.join(Path("build")));
    options.library = Optional<driver.LibraryKind>.Value(driver.LibraryKind.Static);
    options.cache = Optional<incremental.Cache>.Value(cache);
    options.in_process = true;
    var setup = link.Setup();
    setup.library = "geo";
    var loaded = link.load_program(source, setup).value();
    expect_equal(loaded.files[0].namespace, "geo/geo");
    expect_true(driver.build(loaded, options).is_ok());
    var names = _archive_names(archive, host.is_apple());
    expect_true(names.contains("_PPoint_40geo_2fgeo"));
    expect_false(names.contains("_PPoint"));
}

# A stamp reads back as written, the magic alone is none, and of a Pepper
# library only the ABI, the platform, the CPU, the runtime, a runtime
# module and a build option both define must match; the runtime checks
# and frame pointers warn. A self-contained library, version 1's
# included, need only be for the platform (#220).
[Test]
stamps_read_back_and_match() {
    var options = HashMap<String, String>();
    options["B"] = "2";
    options["A"] = "1";
    var stamp = link.make_stamp("0.1.0", "linux", "x86_64", ["prelude"], options);
    stamp.kind = link.KIND_PEPPER;
    stamp.cpu = "x86-64";
    stamp.checks = "overflow";
    stamp.library = "geo";
    stamp.init = "__pep_library_init.geo";
    stamp.release = "__pep_library_release.geo";
    stamp.needs = ["base"];
    stamp.modules = ["json 0123", "time 4567"];
    expect_equal(",".join(stamp.options), "A=1,B=2");
    var parsed = link.parse_stamp(stamp.text()).value();
    expect_equal(parsed.text(), stamp.text());
    expect_false(link.parse_stamp(link.STAMP_MAGIC).is_value());
    expect_false(link.stamp_mismatch(parsed, stamp).is_value());
    # A build that links the runtime library says so, and takes only a
    # library that does too.
    var shared = link.parse_stamp(stamp.text()).value();
    shared.runtime_link = link.RUNTIME_LINK_SHARED;
    expect_equal(link.parse_stamp(shared.text()).value().runtime_link, link.RUNTIME_LINK_SHARED);
    expect_true(link.runtime_link_mismatch(stamp, shared).value().starts_with("holds no runtime"));
    expect_true(link.runtime_link_mismatch(shared, stamp).value().starts_with("links the runtime shared library"));
    expect_false(link.runtime_link_mismatch(shared, shared).is_value());

    var newer = link.make_stamp("0.2.0", "linux", "x86_64", ["prelude"], HashMap<String, String>());
    newer.cpu = "x86-64";
    expect_false(link.stamp_mismatch(stamp, newer).is_value());
    var mac = link.make_stamp("0.1.0", "macos", "aarch64", ["prelude"], options);
    expect_equal(link.stamp_mismatch(stamp, mac).value(), "this build is for macos aarch64");
    # The runtime's text may differ; its interface may not, once both
    # stamps have it.
    var runtime = link.make_stamp("0.1.0", "linux", "x86_64", ["changed"], options);
    runtime.cpu = "x86-64";
    expect_false(link.stamp_mismatch(stamp, runtime).is_value());
    stamp.runtime_interface = "aaaa";
    expect_false(link.stamp_mismatch(stamp, runtime).is_value());
    runtime.runtime_interface = "bbbb";
    expect_equal(
        link.stamp_mismatch(stamp, runtime).value(), "this build's runtime interface differs (aaaa there, bbbb here)"
    );
    runtime.runtime_interface = "aaaa";
    expect_false(link.stamp_mismatch(stamp, runtime).is_value());
    stamp.interface = "cccc";
    expect_equal(link.parse_stamp(stamp.text()).value().text(), stamp.text());
    expect_true(stamp.text().contains($"\nrecord {link.RECORD_VERSION}\nruntime-interface aaaa\ninterface cccc\n"));
    var record = link.parse_stamp(stamp.text()).value();
    record.record += 1;
    expect_equal(
        link.stamp_mismatch(record, stamp).value(),
        $"its interface is record version {link.RECORD_VERSION + 1}, and this build reads version {link.RECORD_VERSION}"
    );
    # A program's stamp names no record version.
    expect_false(newer.text().contains("record"));
    var abi = link.parse_stamp(stamp.text()).value();
    abi.abi += 1;
    expect_equal(
        link.stamp_mismatch(abi, stamp).value(), $"this build is pepper 0.1.0 (ABI {link.ABI_VERSION}) for linux x86_64"
    );
    newer.cpu = "x86-64-v3";
    expect_equal(
        link.stamp_mismatch(stamp, newer).value(), "it is for the CPU 'x86-64', and this build for 'x86-64-v3'"
    );
    newer.cpu = "x86-64";
    newer.modules = ["json 89ab"];
    expect_equal(
        link.stamp_mismatch(stamp, newer).value(), "the runtime module 'json' differs (0123 there, 89ab here)"
    );
    newer.modules = ["json 0123", "zip 0000"];
    expect_false(link.stamp_mismatch(stamp, newer).is_value());
    newer.frame_pointers = true;
    expect_equal(
        "; ".join(link.stamp_warnings(stamp, newer)),
        "with the runtime checks 'overflow', and this build with ''; without frame pointers, and this build with"
    );

    # Self-contained: any ABI and runtime, but not another platform.
    var c = link.parse_stamp("pepper-stamp 1\nversion 0.12.0\nabi 1\ntarget linux x86_64\nruntime ffff\n").value();
    expect_equal(c.kind, link.KIND_C);
    expect_false(link.stamp_mismatch(c, newer).is_value());
    expect_true(link.stamp_warnings(c, newer).is_empty);
    expect_equal(link.stamp_mismatch(c, mac).value(), "this build is for macos aarch64");
}

# A runtime that needs a newer compiler says so at its constant (#220): a
# forced import is a prelude file, as the runtime's are.
[Test]
a_runtime_needing_a_newer_compiler_says_so() {
    var folder = TempFolder("compiler_level");
    var root = folder.path;
    File.write_text(root.join(Path("needs.pep")), $"const {link.REQUIRED_LEVEL_NAME} = {link.COMPILER_LEVEL + 1};\n");
    File.write_text(root.join(Path("main.pep")), "main(): int {\n    return 0;\n}\n");
    var setup = link.Setup();
    setup.forced_imports = [root.join(Path("needs.pep")).to_string()];
    var program = link.load_program(root.join(Path("main.pep")), setup).value();
    var errors = program.check_diagnostics();
    expect_equal(errors.count, 1 as ulong);
    expect_equal(
        errors[0].message,
        $"the runtime needs compiler level {link.COMPILER_LEVEL + 1}, and this compiler is level {link.COMPILER_LEVEL}: build it with a newer compiler (CI: move the stage 0 pin, .github/stage0)"
    );
    expect_equal(errors[0].location.value().span.start, 24 as ulong);
}
