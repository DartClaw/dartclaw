<!-- Everything above § DartClaw mirrors `guidelines/dart-effective.md` in the maintainer's home repo; put DartClaw-only rules under § DartClaw. -->
# Effective Dart Guidelines

Dart rules agents get wrong, current through Dart 3.14 (checked against dart.dev on 2026-11-25). Rules that `dart analyze` enforces under § Linter Configuration are left out: fix the diagnostic instead.
Sources: [Effective Dart](https://dart.dev/effective-dart), [language docs](https://dart.dev/language), [linter rules](https://dart.dev/tools/linter-rules).


## Style

- **Names.** Constants are `lowerCamelCase` (`defaultTimeout`), never `SCREAMING_CAPS` or a `k` prefix. Acronyms and abbreviations longer than two letters capitalize like words (`HttpClient`, `Uri`); a two-letter one keeps its English capitalization (`ID`, `UI`, `IO`, but `Mr`), and all of it goes lowercase at the start of a `lowerCamelCase` name (`httpConnection`, `idToken`). No leading `_` on locals or parameters; `_` for an unused parameter.
- **Imports.** `dart:`, then `package:`, then relative, alphabetical within each. Relative imports between files inside `lib/`; `package:` imports from outside `lib/` (`test/`, `bin/`); never import another package's `src/`.
- **Formatting is `dart format` only.** Its line length is the `formatter: page_width:` key in `analysis_options.yaml`. The formatter is language-versioned: the 3.13 style (blank lines inserted between import sections, revised method-chain splitting) applies once the package's `environment: sdk:` reaches 3.13, so land that one-time reformat as its own commit.


## Documentation

- `///` on every public declaration a reader can't fully read from its signature: a one-sentence summary as its own paragraph, then a body only for invariants and constraints. Reference with `[Name]`; write prose, not `@param`/`@return`; fence code blocks.
- Skip self-evident getters, constructors, and `toString()` overrides.

### Proportionality & Anti-Rot

Dartdoc budget follows visibility, not implementation size:

| Tier | Write |
|---|---|
| Exported public API | Full Effective Dart: summary, body with invariants, `[Type]` refs, an example when non-trivial. The reader has no source. |
| Internal (`lib/src/`, not exported) | Summary plus only what the signature can't say: invariants, ordering, pre- and postconditions. |
| Private (`_`) | Nothing, unless the reason is surprising (a workaround for a named bug, a subtle invariant). |

Inline `//` comments default to none at every tier: write one only for a workaround, hidden constraint, or invariant the code cannot show.

- **Drift is worse than absence.** Fix or delete a wrong comment on sight, in any file you touch.
- **No planning history.** Story IDs, PR numbers, "added for the X flow", "used by Y" belong in git history. Durable rationale links an ADR.
- **Don't mirror control flow.** A dartdoc that enumerates a `switch`'s cases drifts from it; summarize and let named `// Case N:` anchors in the body carry the detail.
- **Don't paraphrase the name** (`/// The harness factory` on `harnessFactory`).
- **Document the contract, not a caller.** "Rewrapped by `Runtime.build()`" couples the doc to code that changes independently.
- **No tombstones** (`// REMOVED`, `// was:`, `// previously:`). Delete the code and the marker.
- **Every TODO has an owner or link** (`// TODO(name):`, `// TODO(#123):`), or it gets fixed now.
- Under `public_member_api_docs`, write the summary first and add a body only for an invariant or a non-obvious reason.


## Usage

- **Types.** Annotate public API types; infer locals (`var`/`final`, no redundant annotation); don't annotate inferred callback parameters. `final` for locals that aren't reassigned, never on parameters (a 3.13 error, see § Dart 3.13).
- **`late`** only when no eager initializer exists and initialization before use is guaranteed; `late final` only with a pure, order-independent initializer.
- **Null safety.** Promote with a check or a pattern, not `as` or `!`. A `final` private field promotes (3.2+), so don't alias it to a local or add `!`.
- **Functions.** Tear-offs over lambdas (`names.forEach(print)`); `=>` for single-expression members; cascades (`..`) instead of returning `this` for chaining.
- **Collections.** `toList()`, and `List.from()` only to change the element type. Return `List.unmodifiable` or an `UnmodifiableListView` rather than an internal mutable collection.
- **Async.** `async`/`await` over `then`; no `async` without an `await` or async error; `Future<void>`, never `Future<Null>` or bare `Future`. No `FutureOr<T>` return type.
- **Errors.** Throw an `Error` only for a programming bug, and never catch one; throw an `Exception` for a runtime failure. Catch with an `on` clause; `rethrow` to keep the stack trace.
- **Control flow.** Patterns, `switch` expressions, and if-case over `is`/`as` chains; collection `if`/`for` elements over building lists imperatively.


## API Design

- One term per concept across the API; no abbreviations beyond universal ones (`id`, `http`, `ui`).
- Most descriptive noun last (`ElementList` → `List<Element>`). Booleans read as adjectives or verbs (`isEnabled`, `hasData`, `canClose`); boolean parameters are named and positive (`includeHidden: true`), never positional.
- Side-effecting methods are imperative verbs (`close()`); value-returning members are nouns (`keys`, `elementAt()`). `toX()` copies, `asX()` returns a view.
- Ranges are start-inclusive, end-exclusive. Required positional parameters first; optional ones named; mandatory named ones `required`.
- Fields are the interface: no trivial getter/setter pairs, and no setter without a getter. A getter for a derived value.
- Type parameters: `E`, `K`, `V`, `T`, `R`, `S`/`U`.
- Make `==` reflexive, symmetric, and transitive, and override `hashCode` with it.


## Software Design

- **Composition over inheritance.** Extend only for a real *is-a* with substitutable behavior and a class designed for it; `implements` to take a contract without code; a mixin for a capability several unrelated types share. Don't extend to share code: extract a function or collaborator.
- **Pick the lightest polymorphism:** a function type for a single-method strategy; `sealed` plus `switch` for a closed set of variants (direct subtypes in the same library), with no `default` or `_` arm, so a new subtype fails to compile until it is handled; an enhanced `enum` for named values with behavior; `abstract interface class` only for an open multi-method contract; an `extension` for methods on a type you don't own. Never `implements` a concrete class you don't own: adapt it behind your own interface.
- **Class modifiers.** `final class` unless designed for subclassing; `base` to allow extension but not implementation.
- **Dependencies.** Constructor injection, no service locator, singleton, or mutable static state, and no DI framework. Depend on a concrete class until a second implementation or a test boundary needs an interface. Constructors do no I/O: use a `start()`/`init()` method or a lazy getter.
- **Cohesion.** Fields private by default. A method that doesn't use `this` is a top-level function. Behavior sits on the class that owns the data. More than four parameters or several optional booleans become a record or options class. A file over ~500 lines or a class with over 15 public members is a hint to extract a collaborator.
- **Values.** `final class` with `final` fields and `const` constructors where possible; a record for small transient shapes; a `final class` with `==`/`hashCode` (or a primary constructor, 3.13+) for named reusable ones; `copyWith` for one-field changes. `freezed` only where the project already runs codegen.
- **Patterns Dart already has.** Strategy is a function parameter; factory is a `factory` constructor; observer is a `Stream` (`StreamController.broadcast()` for several listeners); iterator is `sync*`/`async*`; builder is named parameters plus `copyWith`; null object is mostly `?.`/`??`.


## Modern Dart Language Features

Features are gated by the package's language version (its `environment: sdk:` lower bound), not by the installed SDK.

| Version | Feature | Replaces |
|---|---|---|
| 3.0 | Records, patterns, switch expressions, if-case, class modifiers | Out-params, `is`/`as` chains, visitors |
| 3.2 | Private final field promotion | `!`, local aliases of fields |
| 3.3 | Extension types | Wrapper classes; bare `String`/`int` IDs |
| 3.6 | Digit separators (`1_000_000`, `0xFF_FF_00_00`) | Comments on magic numbers |
| 3.7 | Wildcard variables (`_`) | Named-but-unused parameters |
| 3.8 | Null-aware elements | `if (x != null) x` in literals |
| 3.10 | Dot shorthands | Repeating the enum or class name |
| 3.12 | Private named parameters | Body assignment of private fields |
| 3.13 | Primary constructors, `new` declarations | Field-plus-constructor boilerplate |
| 3.14 | None (runtime and tooling changes only, § Dart 3.14) | – |

**If-case** matches and binds in one statement, replacing a type test plus casts:

```dart
if (json case {'name': final String name, 'age': final int age}) register(name, age);
```

**Private final field promotion (3.2+)** needs a `final`, private field with no other declaration of that name in the library; private abstract getters promote too (3.3+). If it won't promote, fix the field, don't add `!`.

**Extension types (3.3+)** give a primitive a distinct static type at zero cost (`extension type UserId(String value) {}`); `implements int` opts into the representation's members. They are erased at runtime, so a `UserId` *is* a `String` to `is`, `as`, and any `Object` receiver: never a trust or security boundary. A `typedef` gives no type distinction.

**Null-aware elements (3.8+)** include an element only when it is non-null, in maps for key and value independently: `[?auth, 'accept: json']`, `{'id': id, 'note': ?note}`.

**Dot shorthands (3.10+)** drop the type name where a context type exists: `Status s = .active;`, `takes(.active)`, `switch (s) { .active => … }`. An `Object?` or `dynamic` target has no context type, so `set.contains(.idle)` doesn't compile. Skip them where a reader can't name the type nearby.

**Private named parameters (3.12+):** `Client({required this._host})` is called as `Client(host: …)`; `_host:` at the call site is an error. Name private fields to read well without the underscore.


## Dart 3.13

Requires language version 3.13 (`sdk: ^3.13.0`).

### Primary Constructors

The class header declares the constructor. A parameter marked `var` or `final` is a *declaring parameter* and induces a field; an unmarked one is a plain parameter, in scope for field initializers.

```dart
class Point(var int x, var int y);
final class Money(final int cents, final String currency);
class Greeter(String who) {
  final String greeting = 'hi $who';
}
```

| Form | Syntax |
|---|---|
| Const | `class const Point(final int x, final int y);` |
| Named / private | `class Point.origin(var int x);` · `class Point._(var int x);` |
| Named parameters | `class Cfg({required var int port, var String host = 'localhost'});` |
| Super parameters | `class Employee(super.name, final String role) extends Person;` |
| Enum | `enum Color(final String hex) { red('#FF0000'); }` (implicitly const) |
| Initializers, body | `this : assert(x >= 0) { … }` · `this : z = x + y;` |

- No `late` or `external` declaring parameters; no field initialized both in its declaration and in an initializer list.
- A const primary constructor has no body, and all its fields are `final`.
- A body can't be `async`, `async*`, `sync*`, or `=>`. A `mixin class` takes no parameters, initializers, or body; an extension type takes exactly one declaring parameter.
- **Use them** where the field list is the constructor: value objects, config, DTOs, enum payloads. **Keep the body form** for several named constructors, factory dispatch, validation branches, or order-dependent initialization.

### `new` in Constructor Declarations

A declaration may say `new` instead of the class name (`new(this.a);`, `new named() : a = 0;`, `factory make() = Legacy.named;`); call sites are unchanged. An empty body takes `;`, also for `mixin M;`, `extension E on int;`, and `extension type Meters(int value);`. The lints that enforce this style are opt-in (§ Linter Configuration), and adoption is all-or-nothing per package.

### Breaking: `final` / `var` on Parameters

`final` and `var` now mark declaring parameters, so on any other formal parameter (method, function, closure, function type, non-primary constructor) they are a compile error, `extraneous_modifier`. Locals, `for (final x in …)`, and catch clauses are unaffected. It is language-versioned: run `dart fix --apply --code=extraneous_modifier` in the commit that raises the constraint.


## Dart 3.14

No language features, so raising the constraint to `^3.14.0` gains nothing. Runtime and tooling changes:

- **macOS spawns with `posix_spawn`.** `Process.start`/`run` resolve a bare executable name against the parent's `PATH`, not the `PATH` in the child's `environment:` (Linux still uses the child's). When they differ, as with a test that puts a stub directory on the child's `PATH`, spawn by absolute path.
- **Typed-data `rangeEquals` is not constant-time** (it lowers to `memcmp` on the VM). Use it for byte-slice equality, never to compare a secret or a signature.
- **`dart migrate` in a pub workspace bumps only the root `pubspec.yaml`** and refuses a member directory. Members keep their own language versions, so bump them by hand.
- **Flow-analysis soundness fix, not language-versioned:** a subpattern in a list, map, or record pattern no longer promotes the whole matched property. `dart analyze` reports code that relied on it.


## Linter Configuration

```yaml
include: package:lints/recommended.yaml

formatter:
  page_width: 120

analyzer:
  language:
    strict-casts: true
    strict-inference: true
    strict-raw-types: true
  errors:
    dead_code: warning

linter:
  rules:
    - prefer_final_locals
    - prefer_single_quotes
    - unnecessary_lambdas
    - unawaited_futures
    - cancel_subscriptions
    - always_declare_return_types
    - avoid_print            # in libraries; CLIs and tools write to stdout deliberately
    - no_literal_bool_comparisons
```

Add `prefer_const_constructors` in Flutter code. Don't enable the deprecated `use_if_null_to_convert_nulls_to_bools`.

**Ratchets.** Run `dart analyze` with a candidate rule, and enable it once it reports zero, so it only blocks regressions: `use_enums`, `prefer_final_in_for_each`, `unnecessary_statements`, `unnecessary_unawaited`, `use_truncating_division`. `unnecessary_breaks`, `unnecessary_ignore`, and `unreachable_from_main` usually report some, and `dart fix` clears the first two.

**Dart 3.13 constructor-style lints.** None is in `core`, `recommended`, or `flutter`; all have `dart fix` support. `unnecessary_type_name_in_constructor` fires on every conventional constructor declaration, so it decides whether a package migrates; adopt all six or none.

| Rule | Enforces |
|---|---|
| `unnecessary_type_name_in_constructor` | `new(…)` over `ClassName(…)` in declarations |
| `use_declaring_parameters` | A declaring parameter over an initializer-list assignment |
| `initialize_in_field_declaration` | Initializing at the field, not in the initializer list |
| `unnecessary_primary_constructor_body` | Dropping an empty `this { }` body |
| `unnecessary_const_in_enum_constructor` | Dropping `const` on generative enum constructors |
| `empty_container_bodies` | `;` over `{}` for empty `mixin`, `extension`, `extension type` bodies |


## DartClaw

- The root `analysis_options.yaml` is the lint authority, not the sample above. It inlines `package:lints` 6.1.0 `core` and `recommended` (refresh the list from the lints repo when upgrading), omits `prefer_initializing_formals`, and enables every ratchet except `unreachable_from_main` and all six Dart 3.13 constructor-style lints; `formatter: page_width: 120`.
- `public_member_api_docs` is on only in `dartclaw_client`, `dartclaw_kernel`, and `dartclaw_search` (their own `analysis_options.yaml`); elsewhere nothing flags a missing dartdoc, so § Documentation is the rule.
