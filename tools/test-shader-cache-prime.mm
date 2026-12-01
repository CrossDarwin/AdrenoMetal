// SPDX-License-Identifier: MIT
#import "../PrimeShaders.h"
#include <cassert>
int main() {
    struct stat st = {};
    st.st_size = 100;
    st.st_mtimespec.tv_sec = 123;
    st.st_mtimespec.tv_nsec = 999;
    std::string path = "/a.metallib", suffix = "\tbuild", base = path + "\tfn";
    auto revision = prime::libraryRevision(st, true);
    std::set<std::string> paths{path + revision};
    auto matches = [&](std::string key) {return prime::functionMatchesInventory(key, suffix, paths, true);};
    assert(matches(base + revision + suffix));
    assert(!matches(base + suffix));
    assert(!matches(base + revision + "\twrong_build"));
    assert(!matches(path + "\t" + revision + suffix));
    assert(!matches("/b.metallib\tfn" + revision + suffix));
    st.st_mtimespec.tv_nsec++;
    assert(!matches(base + prime::libraryRevision(st, true) + suffix));
    st.st_mtimespec.tv_nsec--; st.st_size++;
    assert(!matches(base + prime::libraryRevision(st, true) + suffix));
    assert(prime::functionMatchesInventory(base + suffix, suffix, {path}, false));
    {
        const std::vector<std::string> original{"/a.metallib", "/b.metallib", "/c.metallib"};
        auto rotated = original;
        auto key = "/b.metallib\tunfinished" + revision + suffix;
        std::set<std::string> inventory{"/b.metallib" + revision};
        assert(!prime::rotateAfterInterruption(rotated, key, "\tother", inventory));
        assert(!prime::rotateAfterInterruption(rotated, key, suffix, {}));
        assert(rotated == original);
        assert(prime::rotateAfterInterruption(rotated, key, suffix, inventory));
        assert((rotated == std::vector<std::string>{"/c.metallib","/a.metallib","/b.metallib"}));
        assert(prime::rotateAfterInterruption(rotated, key, suffix, inventory));
        assert(rotated.back() == "/b.metallib");
        char cursor[] = "/tmp/prime-cursor.XXXXXX";
        int fd = mkstemp(cursor);
        assert(fd >= 0);
        close(fd);
        prime::writeCurrent(cursor, key);
        assert(prime::interruptedFunction(cursor) == key);
        prime::writeCurrent(cursor, std::string(20000,'x'));
        assert(prime::interruptedFunction(cursor).empty());
        prime::writeCurrent(cursor, "two\nlines");
        assert(prime::interruptedFunction(cursor).empty());
        unlink(cursor);
    }
    @autoreleasepool {
        assert([prime::missingLinkedFunction(@"NeedsInput(LinkedFunction { symbol: \"foo::bar\" })") isEqual:@"foo::bar"]);
        assert([prime::missingLinkedFunction(@"Translation { error: NeedsInput(LinkedFunction { symbol: \\\"prefixPrimary_u\\\" }) }") isEqual:@"prefixPrimary_u"]);
        assert(!prime::missingLinkedFunction(nil));
        assert(!prime::missingLinkedFunction(@"LinkedFunction { symbol: bad }"));
        assert(!prime::missingLinkedFunction(@"LinkedFunction { symbol: \"x"));
    }
    return 0;
}
