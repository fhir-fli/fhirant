import 'package:hooks/hooks.dart';
import 'package:native_toolchain_rust/native_toolchain_rust.dart';

/// Builds the Rust crate in `rust/` for the platform being built and bundles
/// it as the code asset `lib/src/bindings.dart` binds to. Needs `rustup` on
/// the PATH; the toolchain itself is the one `rust/rust-toolchain.toml` names,
/// which rustup downloads on first use.
void main(List<String> args) async {
  await build(args, (input, output) async {
    await const RustBuilder(
      assetName: 'src/bindings.dart',
    ).run(input: input, output: output);
  });
}
