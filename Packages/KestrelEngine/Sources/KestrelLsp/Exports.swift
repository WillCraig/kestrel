// Re-export the engine modules KestrelLsp's public API is built on so callers
// can name Buffer, JSONValue and fuzzy scoring without adding separate target
// dependencies. Settings is not re-exported wholesale (it also declares a
// JSONValue type); the aliases below expose the settings types used by the
// registry API without creating a JSONValue ambiguity.
@_exported import KestrelBuffer
@_exported import KestrelRemoteProto
@_exported import KestrelSearch
import KestrelSettings

public typealias EngineSettings = KestrelSettings.Settings
public typealias EngineLspSettings = KestrelSettings.LspSettings
public typealias EngineLanguageOverride = KestrelSettings.LanguageOverride
public typealias EngineLspOverride = KestrelSettings.LspOverride
public typealias EngineEffectiveLanguageSettings = KestrelSettings.EffectiveLanguageSettings
