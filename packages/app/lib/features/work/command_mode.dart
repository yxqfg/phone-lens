/// Conservative client-side grammar for the first-party work commands.
///
/// This mirrors the host's builtin command table. It is intentionally limited
/// to commands whose DSH handler contract is known: third-party commands must
/// keep their trailing text as arguments unless the host explicitly advertises
/// another `inputMode`.
enum WorkBuiltinInputMode {
  standalone,
  parameter,
  commandText,
  commandWithPrompt,
  clientAction,
}

const Map<String, WorkBuiltinInputMode> workBuiltinInputModes =
    <String, WorkBuiltinInputMode>{
  'compact': WorkBuiltinInputMode.standalone,
  'export': WorkBuiltinInputMode.standalone,
  'permission': WorkBuiltinInputMode.parameter,
  'goal': WorkBuiltinInputMode.commandText,
  'feedback': WorkBuiltinInputMode.commandText,
  'plan': WorkBuiltinInputMode.commandWithPrompt,
};

WorkBuiltinInputMode? workBuiltinInputModeFor(String canonicalName) =>
    workBuiltinInputModes[canonicalName.toLowerCase()];

bool workBuiltinIsStandalone(String canonicalName) =>
    workBuiltinInputModeFor(canonicalName) == WorkBuiltinInputMode.standalone;
