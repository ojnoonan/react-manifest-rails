# Build sources for the vendored bundles (ast_extractor.js)

`../ast_extractor.js` is a pre-built, committed bundle (Acorn + acorn-jsx +
our own extraction logic) — it is NOT built at gem install or run time.
Rebuild it only when updating Acorn/acorn-jsx or changing extraction logic.

    cd lib/react_manifest/vendor/build
    npm ci
    npx esbuild entry.js --bundle --format=iife --minify --outfile=../ast_extractor.js

Verify the rebuilt file with:

    node -e '
      const fs = require("fs");
      eval(fs.readFileSync("../ast_extractor.js", "utf8"));
      console.log(JSON.stringify(__astExtractor.extractUsages("<Foo />")));
    '

Expected output: `{"success":true,"usages":["Foo"]}`

## Sucrase inside ast_extractor.js

`entry.js` imports Sucrase 3.35.1 (pinned in package.json), so `ast_extractor.js` is the whole engine: one MiniRacer
context for analysis and the JSX transform (`processSource`, `lowerSource`). The build
command above is the only one. Keep `ReactManifest::Transform::Sucrase::VERSION` equal to the pinned version
(a test compares it with `__astExtractor.sucraseVersion`).

`__astExtractor.analyzeSource(content)` is the analysis of one parse. `processSource(content, path)` is the same parse
plus turning top-level `const`/`let`/`class` into `var` and the JSX lowering, so each app file is parsed once per cold build.

`__astExtractor.minify(code, opts)` (from `minify.js`) is the production minifier the native pipeline runs on every
shipped file: comments and whitespace by token re-emission with explicit `;` at every ASI point, then renaming of
function-local bindings from a scope analysis (never program-scope names; nothing in a file with `with` or direct
`eval`; bindings that name a PascalCase function or class keep their name). Non-ASCII in strings, regexps and
untagged templates comes out as `\u` escapes, so a server that sends no charset cannot garble it. Each output is
reparsed and compared with the input AST modulo the renaming before it is returned. The self-check shares the scope
analysis it checks, so `test/react_manifest/minify_test.rb` also runs the fixtures in `test/fixtures/minify/` and
seeded random programs (`fuzz.js`) before and after.
