/// Opening a FHIRant store in a browser: drift's web database, UNENCRYPTED
/// (`openUnencryptedWebStore`, `deleteWebStore`). Import it beside
/// `package:fhirant_db/fhirant_db.dart`, from code that a web build alone
/// reaches; it does not compile for a device.
library;

export 'db/store_files_web.dart';
