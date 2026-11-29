import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app/app.dart';
import 'app/providers.dart';
import 'core/layout/yb_orientation.dart';
import 'data/db/yb_database.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await YbOrientation.lockPortrait();
  final database = await YbDatabase.open();
  final preferences = await SharedPreferences.getInstance();
  runApp(
    ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(database),
        preferencesProvider.overrideWithValue(preferences),
      ],
      child: const YbApp(),
    ),
  );
}
