import 'package:flutter_test/flutter_test.dart';
import 'package:simple_schedule/services/database_schema.dart';
import 'package:simple_schedule/services/database_service.dart';
import 'package:simple_schedule/services/demo_workspace_seeder.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test(
    'DemoWorkspaceSeeder wipes legacy data and populates full 2026 Fall workspace',
    () async {
      final db = await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: WorkspaceDatabaseSchema.version,
          onConfigure: DatabaseService.onConfigure,
          onCreate: DatabaseService.onCreate,
          onUpgrade: DatabaseService.onUpgrade,
        ),
      );
      addTearDown(db.close);

      final service = DatabaseService.withDatabase(db);
      final activeId = await DemoWorkspaceSeeder.resetAndSeedShowcase(service);
      expect(activeId, DemoWorkspaceSeeder.activeSemesterId);

      final semesters = await service.getSemesters();
      expect(semesters.length, 2);

      final subjects = await service.getSubjectsBySemester(activeId);
      expect(subjects.length, 8);

      final tasks = await service.getTaskEvents(semesterId: activeId);
      expect(tasks.length, 9);
      expect(tasks.where((t) => !t.isDone).length, 7);

      final dsNotes = await service.getNotesBySubject('sub-ds');
      expect(dsNotes.length, 2);

      final dsQuizzes = await service.getQuizQuestionsBySubject('sub-ds');
      expect(dsQuizzes.length, 8);

      final dsWrong = await service.getQuizQuestionsBySubject(
        'sub-ds',
        wrongOnly: true,
      );
      expect(dsWrong.length, 2);
    },
  );
}
