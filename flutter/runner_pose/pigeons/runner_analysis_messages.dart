import 'package:pigeon/pigeon.dart';

class RunnerAnalysisPointMessage {
  RunnerAnalysisPointMessage({required this.x, required this.y});

  double x;
  double y;
}

class RunnerAnalysisCalibrationMessage {
  RunnerAnalysisCalibrationMessage({
    this.startLine,
    this.endLine,
    this.distanceM,
    this.homographyImagePoints,
    this.homographyWorldPointsM,
    this.roiX,
    this.roiY,
    this.imagePointsNormalized,
  });

  List<RunnerAnalysisPointMessage?>? startLine;
  List<RunnerAnalysisPointMessage?>? endLine;
  double? distanceM;
  List<RunnerAnalysisPointMessage?>? homographyImagePoints;
  List<RunnerAnalysisPointMessage?>? homographyWorldPointsM;
  List<double?>? roiX;
  List<double?>? roiY;

  /// True when image points and ROI are 0...1 fractions of the oriented video
  /// frame; the native side scales them by the dimensions it reads from the file.
  bool? imagePointsNormalized;
}

/// The sand pit and take-off line marked on a long jump's pit camera.
class RunnerAnalysisPitMessage {
  RunnerAnalysisPitMessage({
    required this.imagePoints,
    required this.worldPointsM,
    this.boardOffsetM,
    this.takeoffLine,
    this.takeoffLineSource,
  });

  /// 0...1 fractions of the oriented video frame, as takeoffLine.
  List<RunnerAnalysisPointMessage?> imagePoints;
  List<RunnerAnalysisPointMessage?> worldPointsM;
  double? boardOffsetM;
  List<RunnerAnalysisPointMessage?>? takeoffLine;
  String? takeoffLineSource;
}

class RunnerAnalysisKinematicsPolicyMessage {
  RunnerAnalysisKinematicsPolicyMessage({
    required this.speedMode,
    required this.butterworthCutoffHz,
    required this.flatInterpolationEpsilonM,
    required this.laneWidthM,
  });

  String speedMode;
  double butterworthCutoffHz;
  double flatInterpolationEpsilonM;
  double laneWidthM;
}

@ConfigurePigeon(PigeonOptions(
  dartOut: 'lib/src/runner_analysis_messages.g.dart',
  swiftOut: 'ios/Classes/RunnerAnalysisMessages.g.swift',
  swiftOptions: SwiftOptions(),
))
class RunnerAnalysisVideoMessage {
  RunnerAnalysisVideoMessage({
    required this.cameraIndex,
    required this.path,
    required this.fps,
    required this.width,
    required this.height,
    required this.rotationDegrees,
    this.calibration,
    this.pit,
  });

  int cameraIndex;
  String path;
  double fps;
  int width;
  int height;
  int rotationDegrees;
  RunnerAnalysisCalibrationMessage? calibration;
  RunnerAnalysisPitMessage? pit;
}

class RunnerAnalysisRequestMessage {
  RunnerAnalysisRequestMessage({
    required this.schemaVersion,
    required this.requestId,
    required this.analysisKind,
    this.comparisonGroupId,
    required this.includeOverlays,
    required this.outputDirectoryPath,
    required this.kinematicsPolicy,
    required this.videos,
  });

  String schemaVersion;
  String requestId;
  String analysisKind;
  String? comparisonGroupId;
  bool includeOverlays;
  String outputDirectoryPath;
  RunnerAnalysisKinematicsPolicyMessage kinematicsPolicy;
  List<RunnerAnalysisVideoMessage?> videos;
}

enum RunnerAnalysisStageMessage {
  validating,
  prescan,
  tracking,
  pose2d,
  pose3d,
  speed,
  gait,
  export,
  sync,
  completed,
  failed,
}

enum RunnerAnalysisEventStatusMessage {
  started,
  progress,
  completed,
  skipped,
  failed,
}

class RunnerAnalysisFailureMessage {
  RunnerAnalysisFailureMessage({
    required this.code,
    required this.message,
    required this.retriable,
  });

  String code;
  String message;
  bool retriable;
}

class RunnerAnalysisEventMessage {
  RunnerAnalysisEventMessage({
    required this.stage,
    required this.status,
    required this.sequence,
    this.progress,
    this.message,
    this.bundlePath,
    this.failure,
  });

  RunnerAnalysisStageMessage stage;
  RunnerAnalysisEventStatusMessage status;
  int sequence;
  double? progress;
  String? message;
  String? bundlePath;
  RunnerAnalysisFailureMessage? failure;
}

@HostApi()
abstract class RunnerAnalysisHostApi {
  @async
  void startAnalysis(RunnerAnalysisRequestMessage request);

  /// The part of a take that needs only this phone's video (`videos` has one
  /// entry, with its index in the take). The completed event's bundlePath is a
  /// file for the phone that combines the take.
  @async
  void startCameraAnalysis(RunnerAnalysisRequestMessage request);

  /// Begins the 2D of a long jump's camera while it films, on the parts of the
  /// video that come into [partsFolder]. [request] is the one of the
  /// startCameraAnalysis that follows, except for the video's path; its
  /// requestId is what the two have in common.
  void startWhileFilming(
      RunnerAnalysisRequestMessage request, String partsFolder);

  /// Stops it, when the take is not going to be analysed.
  void cancelWhileFilming();

  /// The rest of the analysis, on every camera's file of take [requestId]. The
  /// completed event's bundlePath is a result bundle, as from startAnalysis.
  @async
  void startCombining(
      String requestId, List<String?> partPaths, int cameraCount);

  @async
  void cancelAnalysis();

  @async
  void dispose();

  /// JPEG of the first frame with the video's rotation applied — the frame
  /// Server's upload thumbnail shows — for picking calibration anchors.
  @async
  Uint8List extractFirstFrame(String videoPath);

  /// Draws on the video at [videoPath] what the server's file at [drawingPath]
  /// says and writes the review video to [outputPath].
  @async
  void drawReviewVideo(
      String videoPath, String drawingPath, String outputPath);

  /// Stops it; drawReviewVideo then fails, and leaves no file.
  void cancelReviewVideo();
}

@FlutterApi()
abstract class RunnerAnalysisFlutterApi {
  void onEvent(RunnerAnalysisEventMessage event);
}
