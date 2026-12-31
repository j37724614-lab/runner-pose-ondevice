import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runner_pose/runner_analysis.dart';
import 'package:runner_pose/src/runner_analysis_messages.g.dart';

class FakeRunnerAnalysisPlatform implements RunnerAnalysisPlatform {
  final events = StreamController<LocalAnalysisEvent>.broadcast();
  LocalAnalysisRequest? receivedRequest;
  var cancelCalls = 0;
  var disposeCalls = 0;

  @override
  Stream<LocalAnalysisEvent> analyze(LocalAnalysisRequest request) {
    receivedRequest = request;
    return events.stream;
  }

  @override
  Stream<LocalAnalysisEvent> analyzeCamera(LocalAnalysisRequest request) =>
      analyze(request);

  @override
  Future<void> startWhileFilming(
      LocalAnalysisRequest request, String partsFolder) async {}

  @override
  Future<void> cancelWhileFilming() async {}

  @override
  Stream<LocalAnalysisEvent> combine(LocalTakeParts take) => events.stream;

  @override
  Future<void> drawReviewVideo(LocalReviewVideo video) async {}

  @override
  Future<void> cancelReviewVideo() async {}

  @override
  Future<void> cancel() async => cancelCalls++;

  @override
  Future<void> dispose() async {
    disposeCalls++;
    await events.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('analyze forwards file paths and exposes native stage events', () async {
    final platform = FakeRunnerAnalysisPlatform();
    final analysis = RunnerAnalysis(platform: platform);
    const request = LocalAnalysisRequest(
      requestId: '11111111-1111-4111-8111-111111111111',
      outputDirectoryPath: '/tmp/results',
      videos: [
        LocalAnalysisVideo(
          cameraIndex: 0,
          path: '/tmp/input.mov',
          fps: 60,
          width: 1920,
          height: 1080,
          rotationDegrees: 0,
        ),
      ],
    );

    final received = <LocalAnalysisEvent>[];
    final subscription = analysis.analyze(request).listen(received.add);
    platform.events.add(const LocalAnalysisEvent(
      stage: LocalAnalysisStage.pose2d,
      status: LocalAnalysisEventStatus.started,
      sequence: 2,
    ));
    platform.events.add(const LocalAnalysisEvent(
      stage: LocalAnalysisStage.completed,
      status: LocalAnalysisEventStatus.completed,
      sequence: 6,
      bundlePath: '/tmp/results/run-id',
    ));
    await Future<void>.delayed(Duration.zero);

    expect(platform.receivedRequest, same(request));
    expect(platform.receivedRequest!.videos.single.path, '/tmp/input.mov');
    expect(received.map((event) => event.stage), [
      LocalAnalysisStage.pose2d,
      LocalAnalysisStage.completed,
    ]);
    expect(received.last.bundlePath, '/tmp/results/run-id');

    await subscription.cancel();
    await analysis.dispose();
  });

  test('cancel and dispose are forwarded to the native platform', () async {
    final platform = FakeRunnerAnalysisPlatform();
    final analysis = RunnerAnalysis(platform: platform);

    await analysis.cancel();
    await analysis.dispose();

    expect(platform.cancelCalls, 1);
    expect(platform.disposeCalls, 1);
  });

  test('Pigeon transport sends paths and converts a completed callback',
      () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    RunnerAnalysisRequestMessage? nativeRequest;
    final startChannel = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.runner_pose.RunnerAnalysisHostApi.startAnalysis',
      RunnerAnalysisHostApi.pigeonChannelCodec,
      binaryMessenger: messenger,
    );
    messenger.setMockDecodedMessageHandler<Object?>(startChannel,
        (message) async {
      nativeRequest =
          (message! as List<Object?>).single! as RunnerAnalysisRequestMessage;
      return <Object?>[null];
    });
    addTearDown(() =>
        messenger.setMockDecodedMessageHandler<Object?>(startChannel, null));
    final disposeChannel = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.runner_pose.RunnerAnalysisHostApi.dispose',
      RunnerAnalysisHostApi.pigeonChannelCodec,
      binaryMessenger: messenger,
    );
    messenger.setMockDecodedMessageHandler<Object?>(
      disposeChannel,
      (_) async => <Object?>[null],
    );
    addTearDown(() =>
        messenger.setMockDecodedMessageHandler<Object?>(disposeChannel, null));

    final platform = PigeonRunnerAnalysisPlatform(binaryMessenger: messenger);
    final events = platform.analyze(const LocalAnalysisRequest(
      requestId: '11111111-1111-4111-8111-111111111111',
      analysisKind: 'long_jump',
      comparisonGroupId: 'compare-1',
      includeOverlays: true,
      kinematicsPolicy: LocalAnalysisKinematicsPolicy(
        speedMode: LocalAnalysisSpeedMode.homography,
        butterworthCutoffHz: 4,
        flatInterpolationEpsilonM: 0.002,
        laneWidthM: 1.25,
      ),
      outputDirectoryPath: '/tmp/results',
      videos: [
        LocalAnalysisVideo(
          cameraIndex: 0,
          path: '/tmp/input.mov',
          fps: 59.94,
          width: 1920,
          height: 1080,
          rotationDegrees: 90,
          calibration: LocalAnalysisCalibration(
            startLine: [
              LocalAnalysisPoint(100, 700),
              LocalAnalysisPoint(100, 900)
            ],
            endLine: [
              LocalAnalysisPoint(1800, 700),
              LocalAnalysisPoint(1800, 900)
            ],
            distanceM: 20,
            homographyImagePoints: [
              LocalAnalysisPoint(100, 700),
              LocalAnalysisPoint(100, 900),
              LocalAnalysisPoint(1800, 700),
              LocalAnalysisPoint(1800, 900),
            ],
            homographyWorldPointsM: [
              LocalAnalysisPoint(0, 0),
              LocalAnalysisPoint(0, 1.22),
              LocalAnalysisPoint(20, 0),
              LocalAnalysisPoint(20, 1.22),
            ],
            roiX: [100, 1800],
            roiY: [700, 900],
          ),
        ),
        LocalAnalysisVideo(
          cameraIndex: 1,
          path: '/tmp/pit.mov',
          fps: 60,
          width: 0,
          height: 0,
          rotationDegrees: 0,
          pit: LocalAnalysisPit(
            imagePoints: [LocalAnalysisPoint(0.2, 0.5)],
            worldPointsM: [LocalAnalysisPoint(9, 2.75)],
            boardOffsetM: 1.5,
            takeoffLine: [
              LocalAnalysisPoint(0.7, 0.5),
              LocalAnalysisPoint(0.72, 0.6)
            ],
            takeoffLineSource: 'manual',
          ),
        ),
      ],
    ));
    final completed = expectLater(
      events,
      emitsInOrder([
        isA<LocalAnalysisEvent>()
            .having(
                (event) => event.stage, 'stage', LocalAnalysisStage.completed)
            .having((event) => event.bundlePath, 'bundlePath',
                '/tmp/results/run-id'),
        emitsDone,
      ]),
    );
    await Future<void>.delayed(Duration.zero);

    expect(nativeRequest!.comparisonGroupId, 'compare-1');
    expect(nativeRequest!.analysisKind, 'long_jump');
    expect(nativeRequest!.includeOverlays, isTrue);
    expect(nativeRequest!.kinematicsPolicy.speedMode, 'homography');
    expect(nativeRequest!.kinematicsPolicy.butterworthCutoffHz, 4);
    expect(nativeRequest!.kinematicsPolicy.flatInterpolationEpsilonM, 0.002);
    expect(nativeRequest!.kinematicsPolicy.laneWidthM, 1.25);
    final video = nativeRequest!.videos.first!;
    expect(video.path, '/tmp/input.mov');
    expect(video.rotationDegrees, 90);
    expect(video.calibration!.distanceM, 20);
    expect(
      video.calibration!.homographyImagePoints,
      hasLength(4),
    );
    expect(video.calibration!.roiX, [100, 1800]);
    expect(video.calibration!.roiY, [700, 900]);
    expect(
      video.calibration!.imagePointsNormalized,
      isFalse,
    );
    expect(video.pit, isNull);
    final pit = nativeRequest!.videos.last!.pit!;
    expect((pit.imagePoints.single!.x, pit.imagePoints.single!.y), (0.2, 0.5));
    expect((pit.worldPointsM.single!.x, pit.worldPointsM.single!.y), (9, 2.75));
    expect(pit.boardOffsetM, 1.5);
    expect(pit.takeoffLine!.map((end) => end!.x), [0.7, 0.72]);
    expect(pit.takeoffLineSource, 'manual');

    final callbackData =
        RunnerAnalysisFlutterApi.pigeonChannelCodec.encodeMessage(<Object?>[
      RunnerAnalysisEventMessage(
        stage: RunnerAnalysisStageMessage.completed,
        status: RunnerAnalysisEventStatusMessage.completed,
        sequence: 6,
        bundlePath: '/tmp/results/run-id',
      ),
    ]);
    await messenger.handlePlatformMessage(
      'dev.flutter.pigeon.runner_pose.RunnerAnalysisFlutterApi.onEvent',
      callbackData,
      (_) {},
    );

    await completed;
    await platform.dispose();
  });

  test('one camera and a whole take start their own native calls', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String, List<Object?>>{};
    for (final method in [
      'startWhileFilming',
      'cancelWhileFilming',
      'startCameraAnalysis',
      'startCombining',
      'dispose',
    ]) {
      final channel = BasicMessageChannel<Object?>(
        'dev.flutter.pigeon.runner_pose.RunnerAnalysisHostApi.$method',
        RunnerAnalysisHostApi.pigeonChannelCodec,
        binaryMessenger: messenger,
      );
      messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
        calls[method] = (message as List<Object?>?) ?? const [];
        return <Object?>[null];
      });
      addTearDown(
          () => messenger.setMockDecodedMessageHandler<Object?>(channel, null));
    }
    const take = '11111111-1111-4111-8111-111111111111';
    Future<void> complete(String path) => messenger.handlePlatformMessage(
          'dev.flutter.pigeon.runner_pose.RunnerAnalysisFlutterApi.onEvent',
          RunnerAnalysisFlutterApi.pigeonChannelCodec.encodeMessage(<Object?>[
            RunnerAnalysisEventMessage(
              stage: RunnerAnalysisStageMessage.completed,
              status: RunnerAnalysisEventStatusMessage.completed,
              sequence: 0,
              bundlePath: path,
            ),
          ]),
          (_) {},
        );

    final platform = PigeonRunnerAnalysisPlatform(binaryMessenger: messenger);
    await platform.startWhileFilming(
        const LocalAnalysisRequest(
          requestId: take,
          analysisKind: 'long_jump',
          outputDirectoryPath: '',
          videos: [
            LocalAnalysisVideo(
              cameraIndex: 1,
              path: '',
              fps: 60,
              width: 0,
              height: 0,
              rotationDegrees: 0,
            ),
          ],
        ),
        '/tmp/parts');
    final [filmed, folder] = calls['startWhileFilming']!;
    expect((filmed! as RunnerAnalysisRequestMessage).requestId, take);
    expect(folder, '/tmp/parts');
    await platform.cancelWhileFilming();
    expect(calls['cancelWhileFilming'], isEmpty);

    final part = platform
        .analyzeCamera(const LocalAnalysisRequest(
          requestId: take,
          outputDirectoryPath: '',
          videos: [
            LocalAnalysisVideo(
              cameraIndex: 1,
              path: '/tmp/cam2.mov',
              fps: 60,
              width: 0,
              height: 0,
              rotationDegrees: 0,
            ),
          ],
        ))
        .last;
    await Future<void>.delayed(Duration.zero);
    await complete('/tmp/part-1.json');
    expect((await part).bundlePath, '/tmp/part-1.json');
    final request =
        calls['startCameraAnalysis']!.single! as RunnerAnalysisRequestMessage;
    expect(request.videos.single!.cameraIndex, 1);

    final bundle = platform
        .combine(const LocalTakeParts(
          requestId: take,
          paths: ['/tmp/part-0.json', '/tmp/part-1.json'],
          cameraCount: 2,
        ))
        .last;
    await Future<void>.delayed(Duration.zero);
    await complete('/tmp/bundle');
    expect((await bundle).bundlePath, '/tmp/bundle');
    expect(calls['startCombining'], [
      take,
      ['/tmp/part-0.json', '/tmp/part-1.json'],
      2,
    ]);
    await platform.dispose();
  });

  test('a review video is drawn by its own native call, and says when it fails',
      () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final channel = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.runner_pose.RunnerAnalysisHostApi.drawReviewVideo',
      RunnerAnalysisHostApi.pigeonChannelCodec,
      binaryMessenger: messenger,
    );
    final asked = <Object?>[];
    var answer = <Object?>[null];
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      asked.add(message);
      return answer;
    });
    addTearDown(
        () => messenger.setMockDecodedMessageHandler<Object?>(channel, null));

    final analysis = RunnerAnalysis(
        platform: PigeonRunnerAnalysisPlatform(binaryMessenger: messenger));
    const video = LocalReviewVideo(
      videoPath: '/tmp/cam1.mp4',
      drawingPath: '/tmp/drawing.json',
      outputPath: '/tmp/review.mp4',
    );
    await analysis.drawReviewVideo(video);
    expect(asked.single,
        ['/tmp/cam1.mp4', '/tmp/drawing.json', '/tmp/review.mp4']);

    answer = ['error', 'another video', null];
    await expectLater(
        analysis.drawReviewVideo(video), throwsA(isA<PlatformException>()));
  });

  test('stopping a review video is its own native call', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final channel = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.runner_pose.RunnerAnalysisHostApi.cancelReviewVideo',
      RunnerAnalysisHostApi.pigeonChannelCodec,
      binaryMessenger: messenger,
    );
    var calls = 0;
    messenger.setMockDecodedMessageHandler<Object?>(channel, (_) async {
      calls++;
      return <Object?>[null];
    });
    addTearDown(
        () => messenger.setMockDecodedMessageHandler<Object?>(channel, null));

    await RunnerAnalysis(
            platform: PigeonRunnerAnalysisPlatform(binaryMessenger: messenger))
        .cancelReviewVideo();
    expect(calls, 1);
  });

  test('extractFirstFrame sends the video path and returns JPEG bytes',
      () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final channel = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.runner_pose.RunnerAnalysisHostApi.extractFirstFrame',
      RunnerAnalysisHostApi.pigeonChannelCodec,
      binaryMessenger: messenger,
    );
    String? receivedPath;
    messenger.setMockDecodedMessageHandler<Object?>(channel, (message) async {
      receivedPath = (message! as List<Object?>).single! as String;
      return <Object?>[
        Uint8List.fromList([0xFF, 0xD8, 0xFF])
      ];
    });
    addTearDown(
        () => messenger.setMockDecodedMessageHandler<Object?>(channel, null));

    final bytes = await extractFirstFrame('/tmp/input.mov',
        binaryMessenger: messenger);

    expect(receivedPath, '/tmp/input.mov');
    expect(bytes, [0xFF, 0xD8, 0xFF]);
  });
}
