import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

const _idKey = 'hr_strap_id';
const _nameKey = 'hr_strap_name';

/// The strap the user picked, remembered so the app reconnects to it.
class PairedStrap {
  final String id;
  final String name;

  const PairedStrap({required this.id, required this.name});
}

final pairedStrapStoreProvider = Provider<PairedStrapStore>(
  (ref) => SecureStoragePairedStrapStore(),
);

abstract class PairedStrapStore {
  Future<PairedStrap?> load();
  Future<void> save(PairedStrap strap);
  Future<void> clear();
}

/// Not sensitive, but flutter_secure_storage is already where the app keeps
/// its other small settings (see ActivityModeController).
class SecureStoragePairedStrapStore implements PairedStrapStore {
  FlutterSecureStorage get _storage => const FlutterSecureStorage();

  @override
  Future<PairedStrap?> load() async {
    final id = await _storage.read(key: _idKey);
    if (id == null || id.isEmpty) return null;
    final name = await _storage.read(key: _nameKey);
    return PairedStrap(id: id, name: name ?? id);
  }

  @override
  Future<void> save(PairedStrap strap) async {
    await _storage.write(key: _idKey, value: strap.id);
    await _storage.write(key: _nameKey, value: strap.name);
  }

  @override
  Future<void> clear() async {
    await _storage.delete(key: _idKey);
    await _storage.delete(key: _nameKey);
  }
}
