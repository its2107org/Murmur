"""Makes Liquid's engine compile its kernels on the phone at load time (as it does on the Mac), instead of at build time.

  python3 scripts/patch_engine.py engine/lfm.mm

Building lfm.metal into the app needs Xcode 27 (an iOS 27 target: Liquid found an iOS 26 build decodes garbage on
iOS 27). Compiling the same source on the phone uses the phone's own Metal compiler, which is what the Mac path does.
"""
import sys

path = sys.argv[1]
src = open(path, encoding="utf-8").read()
old = """#if TARGET_OS_IPHONE
  id<MTLLibrary> lib = [dev newDefaultLibrary];  // the app compiles lfm.metal at build time
  if (!lib) die("no Metal library in the app");
  return lib;
#else
  char exe[4096];
  uint32_t n = sizeof(exe);
  _NSGetExecutablePath(exe, &n);
  std::string dir(exe);
  dir = dir.substr(0, dir.find_last_of('/'));
  NSError* err = nil;
  NSString* src = [NSString stringWithContentsOfFile:@((dir + "/lfm.metal").c_str()) encoding:NSUTF8StringEncoding error:&err];"""
new = """#if TARGET_OS_IPHONE
  NSError* err = nil;
  NSString* path = [[NSBundle mainBundle] pathForResource:@"lfm" ofType:@"metal"];
  NSString* src = path ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&err] : nil;
#else
  char exe[4096];
  uint32_t n = sizeof(exe);
  _NSGetExecutablePath(exe, &n);
  std::string dir(exe);
  dir = dir.substr(0, dir.find_last_of('/'));
  NSError* err = nil;
  NSString* src = [NSString stringWithContentsOfFile:@((dir + "/lfm.metal").c_str()) encoding:NSUTF8StringEncoding error:&err];
#endif"""
assert src.count(old) == 1, "lfm.mm changed: update scripts/patch_engine.py"
src = src.replace(old, new)
# The Mac branch's closing #endif now sits after the shared compile code; drop the original one.
tail_old = """  if (!lib) die(std::string("kernel compilation failed: ") + err.localizedDescription.UTF8String);
  return lib;
#endif
}"""
assert src.count(tail_old) == 1, "lfm.mm changed: update scripts/patch_engine.py"
src = src.replace(tail_old, """  if (!lib) die(std::string("kernel compilation failed: ") + err.localizedDescription.UTF8String);
  return lib;
}""")
open(path, "w", encoding="utf-8").write(src)
print("lfm.mm: kernels compile on the device")
