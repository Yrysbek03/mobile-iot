// Драйвер для `flutter drive --profile`: сохраняет сводки кадров
// (watchPerformance) в build/<ключ>.timeline_summary.json.
import 'package:integration_test/integration_test_driver.dart';

Future<void> main() => integrationDriver(
      responseDataCallback: (data) async {
        if (data == null) return;
        await writeResponseData(data, testOutputFilename: 'lab12_dashboard_frames');
      },
    );
