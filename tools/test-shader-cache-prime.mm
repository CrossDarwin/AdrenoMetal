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
    @autoreleasepool {
        assert([prime::missingLinkedFunction(@"NeedsInput(LinkedFunction { symbol: \"foo::bar\" })") isEqual:@"foo::bar"]);
        assert([prime::missingLinkedFunction(@"Translation { error: NeedsInput(LinkedFunction { symbol: \\\"prefixPrimary_u\\\" }) }") isEqual:@"prefixPrimary_u"]);
        assert(!prime::missingLinkedFunction(nil));
        assert(!prime::missingLinkedFunction(@"LinkedFunction { symbol: bad }"));
        assert(!prime::missingLinkedFunction(@"LinkedFunction { symbol: \"x"));
    }
    return 0;
}
