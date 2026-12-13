  // lib/presentation/screens/calibration_screen.dart
  import 'dart:async';
  import 'dart:math' as math;

  import 'package:flutter/material.dart';
  import 'package:ml_linalg/matrix.dart';

  import 'package:pickup_table/core/constants/index.dart';
  import 'package:pickup_table/core/di/index.dart';
  import 'package:pickup_table/domain/entities/index.dart';
  import 'package:pickup_table/domain/repositories/index.dart';

  class CalibrationPair {
    final Offset src; // 센서 Raw (x, y)
    final double z;
    final Offset dst; // 화면 UI (u, v)
    CalibrationPair(this.src, this.z, this.dst);
  }

  /// What the screen is doing before/around the 9-point capture:
  /// 1. [preparing]: the ToF is capturing the empty-table background
  ///    reference (cal_restart) — the table must stay clear.
  /// 2. [orientationPlace]: a cup on the top-center spot tells which way up
  ///    the camera is mounted (top = as is, bottom = rotated 180°,
  ///    left/right = rotated 90°, not supported).
  /// 3. [orientationRemove]: wait until that cup is gone from that spot.
  /// 4. [applying]: cal_restart again with the decided orientation, so the
  ///    background reference is captured in it from the start.
  /// 5. [points]: the 9-point capture, then the validation view.
  enum _CalibPhase { preparing, orientationPlace, orientationRemove, applying, points }

  class CalibrationScreen extends StatefulWidget {
    final Offset? currentRawPos; // 메인에서 넘겨주는 실시간 Raw 좌표
    // Latest ToF calib_status for the current cal_restart (null until the
    // first one arrives).
    final TofCalibStatus? tofCalibStatus;
    // Changes on every FlowHub START_CALIBRATION — restarts this screen
    // from the preparing phase.
    final int sessionId;
    // Sends cal_restart with the orientation decided here.
    final void Function(bool flipped) onRestartTof;
    final double? currentRawZ;
    final Function(List<CalibrationPair>) onComplete;
    final VoidCallback onCancel;
    final VoidCallback? onValidationEntered;
    final VoidCallback? onCalibExit;

    const CalibrationScreen({
      super.key,
      this.currentRawPos,
      this.tofCalibStatus,
      required this.sessionId,
      required this.onRestartTof,
      this.currentRawZ,
      required this.onComplete,
      required this.onCancel,
      this.onValidationEntered,
      this.onCalibExit,
    });

    @override
    State<CalibrationScreen> createState() => CalibrationScreenState();
  }

  class CalibrationScreenState extends State<CalibrationScreen> {
    final CoordinateRepository _coordinateRepository = getIt<CoordinateRepository>();

    _CalibPhase _phase = _CalibPhase.preparing;
    Timer? _phaseTicker;
    // When the current preparing/applying wait started (camera timeout).
    DateTime _waitStartedAt = DateTime.now();
    DateTime? _lastStatusAt;
    // Objects already there when the orientation step began (noise) —
    // never taken for the orientation cup.
    List<Offset> _orientIgnoredRaw = [];
    Offset? _orientCandidate;
    DateTime? _orientCandidateSince;
    bool _orientError = false;
    bool _decidedFlipped = false;
    Offset? _orientCupRaw;
    DateTime _lastSeenNearCup = DateTime.now();

    static const Duration _orientStableDuration = Duration(seconds: 2);
    static const Duration _cupGoneDuration = Duration(milliseconds: 1500);
    static const Duration _cameraTimeout = Duration(seconds: 15);
    static const Duration _statusFreshness = Duration(seconds: 1);
    static const double _orientStablePx = 20.0;
    static const double _cupNearPx = 60.0;
    static const Offset _orientTarget = Offset(960, 80);

    int currentStep = 0;
    List<CalibrationPair> collectedPairs = [];

    Timer? _countdownTimer;
    int _secondsRemaining = 3;
    bool _isCountingDown = false;
    Offset? _lastStablePos;
    bool _isInsideTarget = false;
    bool _isValidationMode = false;
    List<Offset> _transformedPoints = []; // 계산된 결과 좌표들
    List<double> _errors = [];
    int _activeValidationTrigger = -1;

    // 디스플레이상의 9개 목표 지점 (1920x1080 기준 적정 마진 적용)
    final List<Offset> targetPoints = [
      const Offset(960, 540),
      const Offset(80, 80),
      const Offset(1840, 80),
      const Offset(1840, 1000),
      const Offset(80, 1000),
      const Offset(960, 80),
      const Offset(1840, 540),
      const Offset(960, 1000),
      const Offset(80, 540),
    ];

    @override
    void didUpdateWidget(CalibrationScreen oldWidget) {
      super.didUpdateWidget(oldWidget);
      if (widget.sessionId != oldWidget.sessionId) {
        _resetToPreparing();
        return;
      }
      if (widget.tofCalibStatus != null && !identical(widget.tofCalibStatus, oldWidget.tofCalibStatus)) {
        _lastStatusAt = DateTime.now();
      }
      if (_phase != _CalibPhase.points) return;
      if (widget.currentRawPos != null) {
        _checkStabilityAndProximity(widget.currentRawPos!);
      } else {
        _isInsideTarget = false;
        _activeValidationTrigger = -1;
        _resetTimer();
      }
    }

    final Offset _restartTriggerPos = const Offset(555, 540); // 4번(150)과 5번(960)의 중간
    final Offset _applyTriggerPos = const Offset(1365, 540);  // 5번(960)과 6번(1770)의 중간

    // 현재 어떤 버튼 위에 컵이 있는지 확인 (0: RESTART, 1: APPLY, -1: NONE)

    void _checkStabilityAndProximity(Offset newPos) {
      if (!_isValidationMode) {
        // --- [기존] 9포인트 캘리브레이션 모드 로직 ---
        double normRawX = newPos.dx / (AppConstants.sensorCenterX * 2);
        double normRawY = newPos.dy / (AppConstants.sensorCenterY * 2);
        double normTargetX = targetPoints[currentStep].dx / 1920.0;
        double normTargetY = targetPoints[currentStep].dy / 1080.0;

        double dist = math.sqrt(math.pow(normRawX - normTargetX, 2) + math.pow(normRawY - normTargetY, 2));
        // 0.5 -> 0.25: still generous enough for an uncalibrated raw<->screen
        // mapping to be off on early points (that's what calibration is
        // solving for), but 0.5 was loose enough that a cup placed near a
        // DIFFERENT target point (e.g. point 5 at (960,80), normalized
        // distance ~0.43 from center) would satisfy the center step too.
        bool currentlyInside = dist < 0.25;

        if (_isInsideTarget != currentlyInside) setState(() => _isInsideTarget = currentlyInside);

        if (currentlyInside) {
          // [개선] lastStablePos가 없어도(첫 프레임이어도) 일단 타이머 시작 시도
          if (_lastStablePos == null) {
            _lastStablePos = newPos;
            if (!_isCountingDown) _startTimer(); // 첫 프레임에 즉시 시작
            return;
          }

          // 이후 데이터가 들어올 때 '안정적(움직임 적음)'이면 타이머 유지
          if ((newPos - _lastStablePos!).distance < 8.0) { // 감도 8.0 -> 15.0으로 완화
            if (!_isCountingDown) _startTimer();
          } else {
            // 많이 움직이면 타이머 리셋
            _lastStablePos = newPos;
            _resetTimer();
          }
        } else {
          _resetTimer();
          _lastStablePos = null; // 원 밖으로 나가면 초기화
        }
      } else {
        // --- 검증(Validation) 모드 자동화 로직 ---
        double normRawX = newPos.dx / (AppConstants.sensorCenterX * 2);
        double normRawY = newPos.dy / (AppConstants.sensorCenterY * 2);

        // 두 트리거 버튼에 대한 정규화 거리 계산
        double distRestart = math.sqrt(math.pow(normRawX - (_restartTriggerPos.dx / 1920.0), 2) + math.pow(normRawY - (540 / 1080.0), 2));
        double distApply = math.sqrt(math.pow(normRawX - (_applyTriggerPos.dx / 1920.0), 2) + math.pow(normRawY - (540 / 1080.0), 2));

        int currentTrigger = -1;
        if (distRestart < 0.20) currentTrigger = 0;
        else if (distApply < 0.20) currentTrigger = 1;

        if (_activeValidationTrigger != currentTrigger) {
          setState(() => _activeValidationTrigger = currentTrigger);
          _resetTimer(); // 버튼을 옮기면 타이머 초기화
        }

        if (currentTrigger != -1) {
          if (_lastStablePos == null) {
            _lastStablePos = newPos;
            if (!_isCountingDown) _startValidationTimer(currentTrigger); // 즉시 시작
            return;
          }
          // 안정성 체크 (감도를 15.0으로 완화하여 미세한 떨림에도 취소되지 않게 함)
          if ((newPos - _lastStablePos!).distance < 15.0) {
            if (!_isCountingDown) _startValidationTimer(currentTrigger);
          } else {
            _lastStablePos = newPos;
            _resetTimer();
          }
        } else {
          _resetTimer();
        }
      }
    }

    void _startValidationTimer(int triggerIndex) {
      setState(() {
        _isCountingDown = true;
        _secondsRemaining = 3;
      });

      _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (_secondsRemaining > 1) {
          setState(() => _secondsRemaining--);
        } else {
          timer.cancel();
          if (triggerIndex == 0) {
            _restartCalibration(); // RESTART 실행
          } else {
            // [핵심] 미세 조정을 했느냐에 따라 다음 단계 결정
            widget.onCalibExit?.call();
            widget.onComplete(collectedPairs);
          }
        }
      });
    }

    void _startTimer() {
      setState(() {
        _isCountingDown = true;
        _secondsRemaining = 3;
      });

      _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (_secondsRemaining > 1) {
          setState(() => _secondsRemaining--);
        } else {
          _handleAutoCapture();
        }
      });
    }

    void _resetTimer() {
      if (_isCountingDown) {
        _countdownTimer?.cancel();
        setState(() {
          _isCountingDown = false;
          _secondsRemaining = 3;
        });
      }
    }

    void _handleAutoCapture() {
      _countdownTimer?.cancel();
      if (widget.currentRawPos == null) return;
      double rawZ = (widget.currentRawZ) ?? AppConstants.totalSensorHeight;
      double currentZ = rawZ;
      debugPrint("📸 [CALIB_STEP ${currentStep + 1}] "
          "Raw(${widget.currentRawPos!.dx.toInt()}, ${widget.currentRawPos!.dy.toInt()}) | "
          "Z: ${widget.currentRawZ?.toStringAsFixed(1)}mm");
      setState(() {
        collectedPairs.add(CalibrationPair(widget.currentRawPos!, currentZ, targetPoints[currentStep]));
        _isCountingDown = false;
        _secondsRemaining = 3;
        _lastStablePos = null;

        if (currentStep < targetPoints.length - 1) {
          currentStep++;
        } else {
          // [수정] 9단계 완료 시 즉시 종료하지 않고 검증 모드로 진입
          _enterValidationMode();
        }
      });
    }

    void _enterValidationMode() {
      try {
        final List<math.Point<double>> src = collectedPairs.map((p) => math.Point(p.src.dx, p.src.dy)).toList();
        final List<math.Point<double>> dst = collectedPairs.map((p) => math.Point(p.dst.dx, p.dst.dy)).toList();
        final List<double> zs = collectedPairs.map((p) => p.z).toList();

        // 1. Run the new solver - it also searches for the optical center
        // (cx, cy) that minimizes the 9 points' reprojection error (assuming
        // the sensor resolution's center 320,240 as is, any gap between that
        // assumption and the real camera center shows only on objects of a
        // different height than the calibration objects - e.g. an ice cup's
        // assumed height. See HomographySolver.solveWithOptimalCenter())
        final result = _coordinateRepository.solveHomographyWithOptimalCenter(src, zs, dst);

        // 2. Apply to the transformer (the center first, then the matrix fitted around it)
        _coordinateRepository.setOpticalCenter(result.cx, result.cy);
        _coordinateRepository.setHomographyMatrix(result.matrix);

        // 3. 프리뷰 갱신
        _updatePreviewPoints();

        setState(() {
          _isValidationMode = true;
          _isCountingDown = false;
        });
        widget.onValidationEntered?.call();
      } catch (e) {
        debugPrint("❌ Calibration Error: $e");
        _restartCalibration();
      }
    }

    void _updatePreviewPoints() {
      List<Offset> newPoints = [];
      List<double> newErrors = [];

      for (int i = 0; i < collectedPairs.length; i++) {
        var p = collectedPairs[i];
        // VisualPull 없이 순수 transform 결과만 확인
        Offset mathRes = _coordinateRepository.transform(p.src.dx, p.src.dy, p.z);

        newPoints.add(mathRes);
        newErrors.add((mathRes - targetPoints[i]).distance);
      }

      setState(() {
        _transformedPoints = newPoints;
        _errors = newErrors;
      });
    }

    void _resetToPreparing() {
      _countdownTimer?.cancel();
      setState(() {
        _phase = _CalibPhase.preparing;
        _waitStartedAt = DateTime.now();
        _lastStatusAt = null;
        _orientIgnoredRaw = [];
        _orientCandidate = null;
        _orientCandidateSince = null;
        _orientError = false;
        _orientCupRaw = null;
        currentStep = 0;
        collectedPairs.clear();
        _isValidationMode = false;
        _isCountingDown = false;
        _secondsRemaining = 3;
        _lastStablePos = null;
        _isInsideTarget = false;
        _activeValidationTrigger = -1;
      });
    }

    void _tickPhase() {
      if (!mounted) return;
      final TofCalibStatus? status = widget.tofCalibStatus;
      final DateTime now = DateTime.now();
      switch (_phase) {
        case _CalibPhase.preparing:
        case _CalibPhase.applying:
          if (status != null && status.isReady) {
            setState(() {
              if (_phase == _CalibPhase.preparing) {
                _phase = _CalibPhase.orientationPlace;
                _orientIgnoredRaw = List.of(status.objects);
              } else {
                _phase = _CalibPhase.points;
                currentStep = 0;
                _lastStablePos = null;
                _isInsideTarget = false;
              }
            });
          } else {
            setState(() {}); // refresh the camera-timeout message
          }
        case _CalibPhase.orientationPlace:
          _tickOrientationPlace(status, now);
        case _CalibPhase.orientationRemove:
          _tickOrientationRemove(status, now);
        case _CalibPhase.points:
          break;
      }
    }

    void _tickOrientationPlace(TofCalibStatus? status, DateTime now) {
      if (status == null || !status.isReady) return;
      const double cx = AppConstants.sensorCenterX;
      const double cy = AppConstants.sensorCenterY;

      // Only objects on the center cross count: the top-center cup shows up
      // above/below the center (as is / rotated 180°) or left/right of it
      // (rotated 90°). Anything near a corner is noise or a hand.
      Offset? best;
      bool bestVertical = true;
      double bestDist = 0;
      for (final Offset o in status.objects) {
        if (_orientIgnoredRaw.any((p) => (p - o).distance < _cupNearPx / 2)) continue;
        final double nx = (o.dx - cx) / cx;
        final double ny = (o.dy - cy) / cy;
        final bool vertical = nx.abs() < 0.3 && ny.abs() > 0.4;
        final bool horizontal = ny.abs() < 0.3 && nx.abs() > 0.4;
        if (!vertical && !horizontal) continue;
        final double d = math.sqrt(nx * nx + ny * ny);
        if (d > bestDist) {
          best = o;
          bestDist = d;
          bestVertical = vertical;
        }
      }

      if (best == null) {
        if (_orientCandidate != null) {
          setState(() {
            _orientCandidate = null;
            _orientCandidateSince = null;
          });
        }
        return;
      }
      if (_orientCandidate == null || (best - _orientCandidate!).distance > _orientStablePx) {
        setState(() {
          _orientCandidate = best;
          _orientCandidateSince = now;
        });
        return;
      }
      if (now.difference(_orientCandidateSince!) < _orientStableDuration) return;

      if (!bestVertical) {
        if (!_orientError) {
          debugPrint("🧭 [CALIB_ORIENT] cup at raw $best -> camera rotated 90°, not supported");
          setState(() => _orientError = true);
        }
        return;
      }
      // Cup seen at the top: the current orientation is right. At the
      // bottom: the camera is the other way round, so invert it.
      final bool cupAtTop = best.dy < cy;
      final bool flipped = cupAtTop ? status.flipped : !status.flipped;
      debugPrint("🧭 [CALIB_ORIENT] cup at raw $best (${cupAtTop ? 'top' : 'bottom'}), "
          "current flipped=${status.flipped} -> flipped=$flipped");
      setState(() {
        _decidedFlipped = flipped;
        _orientCupRaw = best;
        _lastSeenNearCup = now;
        _orientError = false;
        _phase = _CalibPhase.orientationRemove;
      });
    }

    void _tickOrientationRemove(TofCalibStatus? status, DateTime now) {
      // Only the spot where the orientation cup was matters — noise
      // elsewhere must not keep the step from finishing. A missing or stale
      // status proves nothing, so it counts as "still there".
      final bool fresh = status != null &&
          status.isReady &&
          _lastStatusAt != null &&
          now.difference(_lastStatusAt!) < _statusFreshness;
      if (!fresh || status.objects.any((o) => (o - _orientCupRaw!).distance < _cupNearPx)) {
        _lastSeenNearCup = now;
        return;
      }
      if (now.difference(_lastSeenNearCup) < _cupGoneDuration) return;

      debugPrint("🧭 [CALIB_ORIENT] cup removed -> cal_restart flipped=$_decidedFlipped");
      widget.onRestartTof(_decidedFlipped);
      setState(() {
        _phase = _CalibPhase.applying;
        _waitStartedAt = now;
      });
    }

    void _restartCalibration() {
      setState(() {
        currentStep = 0;
        collectedPairs.clear();
        _isValidationMode = false;
        _isCountingDown = false;
      });
      widget.onValidationEntered?.call();
    }

    @override
    void initState() {
      super.initState();
      // 🌟 진입 시 캘리브레이션 모드 활성화 (Gain 무효화)
      _coordinateRepository.isCalibrationMode = true;
      _phaseTicker = Timer.periodic(const Duration(milliseconds: 200), (_) => _tickPhase());
      //debugPrint("🛠 [MODE] 캘리브레이션 모드 진입: Gain 비활성화");
    }

    @override
    void dispose() {
      _coordinateRepository.isCalibrationMode = false;
      //debugPrint("🚀 [MODE] 캘리브레이션 모드 종료: Gain 활성화");
      _countdownTimer?.cancel();
      _phaseTicker?.cancel();
      super.dispose();
    }

    @override
    Widget build(BuildContext context) {
      if (_isValidationMode) return _buildValidationView();
      if (_phase != _CalibPhase.points) return _buildPreCalibrationView();
      Color activeColor = _isCountingDown ? Colors.greenAccent : Colors.redAccent;
      return Container(
        color: Colors.black.withOpacity(0.95),
        child: Stack(
          children: [
            _buildTopGuide(activeColor),
            _buildTargetCircle(activeColor),
            _buildMinimap(activeColor),
          ],
        ),
      );
    }
    Widget _buildValidationView() {
      return Container(
        // 배경색을 약간 투명하게 하여 메인 화면이 살짝 보이게 할 수도 있습니다.
        color: Colors.black.withOpacity(0.98),
        child: Stack(
          children: [
            // 1. 상단 타이틀
            const Positioned(
              top: 60, left: 0, right: 0,
              child: Center(
                child: Text("CALIBRATION RESULT",
                    style: TextStyle(color: Colors.cyanAccent, fontSize: 40, fontWeight: FontWeight.bold)),
              ),
            ),

            // 2. 오차 선 (화면 전체에 한 번에 그리기 위해 Positioned.fill 사용)
            Positioned.fill(
              child: CustomPaint(
                painter: AllErrorLinesPainter(
                  targets: targetPoints,
                  results: _transformedPoints,
                ),
              ),
            ),

            // 3. 각 지점별 목표/결과 포인트 (중첩 Stack 제거)
            for (int i = 0; i < 9; i++) ...[
              // 목표 위치 (회색 점선 원 느낌)
              Positioned(
                left: targetPoints[i].dx - 40,
                top: targetPoints[i].dy - 40,
                child: Container(
                  width: 80, height: 80,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white10, width: 2),
                  ),
                ),
              ),

              // 결과 위치 (실제 계산된 점)
              Positioned(
                left: _transformedPoints[i].dx - 10,
                top: _transformedPoints[i].dy - 10,
                child: Container(
                  width: 20, height: 20,
                  decoration: BoxDecoration(
                    color: _errors[i] < 15.0 ? Colors.greenAccent : Colors.orangeAccent,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: (_errors[i] < 15.0 ? Colors.greenAccent : Colors.orangeAccent).withOpacity(0.5),
                        blurRadius: 10,
                      )
                    ],
                  ),
                ),
              ),

              // 오차 수치 텍스트
              Positioned(
                left: targetPoints[i].dx - 50,
                top: targetPoints[i].dy + 45,
                width: 100,
                child: Center(
                  child: Text(
                    "${_errors[i].toStringAsFixed(1)}px",
                    style: TextStyle(
                      color: _errors[i] < 15.0 ? Colors.greenAccent : Colors.orangeAccent,
                      fontSize: 14,
                      fontWeight: FontWeight.bold,
                      backgroundColor: Colors.black45,
                    ),
                  ),
                ),
              ),
              Positioned(
                left: targetPoints[i].dx - 50,
                top: targetPoints[i].dy + 65, // 오차 텍스트보다 살짝 아래
                width: 100,
                child: Center(
                  child: Text(
                    "v-Z: ${_coordinateRepository.getCorrectedZ(collectedPairs[i].src.dx, collectedPairs[i].src.dy, collectedPairs[i].z).toInt()}mm",
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                      backgroundColor: Colors.black54,
                    ),
                  ),
                ),
              ),
            ],

            _buildActionTrigger(
              position: _restartTriggerPos,
              label: "RESTART",
              color: Colors.redAccent,
              isActive: _activeValidationTrigger == 0,
            ),

            // [신규] 자동화 트리거 서클 (APPLY 존)
            _buildActionTrigger(
              position: _applyTriggerPos,
              label: "APPLY & EXIT",
              color: Colors.cyanAccent,
              isActive: _activeValidationTrigger == 1,
            ),
          ],
        ),
      );
    }

    Widget _buildActionTrigger({
      required Offset position,
      required String label,
      required Color color,
      required bool isActive, // 컵이 영역 안에 있음
    }) {
      // 카운트다운 중일 때만 액티브 색상을 쓰고, 아니면 희미한 흰색(대기) 처리
      bool isTriggered = isActive && _isCountingDown;
      Color displayColor = isTriggered ? color : Colors.white24;

      return Positioned(
        left: position.dx - 100,
        top: position.dy - 100,
        child: Column(
          children: [
            Container(
              width: 200,
              height: 200,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: displayColor,
                  width: isTriggered ? 8 : 2, // 카운트다운 시작 시 테두리 강조
                ),
                boxShadow: [
                  if (isTriggered) BoxShadow(color: color.withOpacity(0.4), blurRadius: 40)
                ],
              ),
              child: Center(
                child: isTriggered
                    ? Text("$_secondsRemaining", style: TextStyle(color: color, fontSize: 60, fontWeight: FontWeight.bold))
                    : Icon(isActive ? Icons.pan_tool : Icons.radio_button_unchecked, color: displayColor, size: 50),
              ),
            ),
            const SizedBox(height: 20),
            Text(label, style: TextStyle(color: displayColor, fontSize: 24, fontWeight: FontWeight.bold)),
          ],
        ),
      );
    }

    Widget _buildTopGuide(Color activeColor) {
      return Positioned(
        top: 100, left: 0, right: 0,
        child: Column(
          children: [
            Text("Step ${currentStep + 2} / 10",
                style: TextStyle(color: activeColor, fontSize: 32, fontWeight: FontWeight.bold)),
            const SizedBox(height: 10),
            Text(
                _isCountingDown
                    ? "Capturing in $_secondsRemaining sec!"
                    : "Move the cup inside the red circle.",
                style: TextStyle(color: activeColor.withOpacity(0.8), fontSize: 18)
            ),
          ],
        ),
      );
    }

    Widget _buildTargetCircle(Color activeColor) { /* 기존 원형 타겟 로직 */
      return Positioned(
        left: targetPoints[currentStep].dx - 75, top: targetPoints[currentStep].dy - 75,
        child: Container(
          width: 150, height: 150,
          decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: activeColor, width: _isInsideTarget ? 8 : 4)),
          child: Center(child: _isCountingDown
              ? Text("$_secondsRemaining", style: TextStyle(color: activeColor, fontSize: 60, fontWeight: FontWeight.bold))
              : Icon(_isInsideTarget ? Icons.pan_tool : Icons.ads_click, color: activeColor, size: 40)),
        ),
      );
    }

    Widget _buildPreCalibrationView() {
      final TofCalibStatus? status = widget.tofCalibStatus;
      final bool waiting = _phase == _CalibPhase.preparing || _phase == _CalibPhase.applying;
      final bool cameraTimedOut = waiting &&
          (status == null || !status.isReady) &&
          DateTime.now().difference(_waitStartedAt) > _cameraTimeout;

      final String title;
      final String message;
      final Color color;
      switch (_phase) {
        case _CalibPhase.preparing:
          title = "Preparing Camera";
          message = "Please keep the table clear. Do not place anything on it.";
          color = Colors.amberAccent;
        case _CalibPhase.applying:
          title = "Applying Camera Orientation";
          message = "Please keep the table clear. Do not place anything on it.";
          color = Colors.amberAccent;
        case _CalibPhase.orientationPlace:
          title = "Step 1 / 10  ·  Camera Orientation";
          if (_orientError) {
            message = "Check the camera mounting direction.";
            color = Colors.redAccent;
          } else if (_orientCandidate != null) {
            message = "Cup detected. Checking the camera orientation...";
            color = Colors.greenAccent;
          } else {
            message = "Place a cup on the circle at the top center of the table.";
            color = Colors.cyanAccent;
          }
        case _CalibPhase.orientationRemove:
        case _CalibPhase.points:
          title = "Step 1 / 10  ·  Camera Orientation";
          message = "Please remove the cup.";
          color = Colors.greenAccent;
      }

      final bool showTarget =
          _phase == _CalibPhase.orientationPlace || _phase == _CalibPhase.orientationRemove;

      return Container(
        color: Colors.black.withValues(alpha: 0.95),
        child: Stack(
          children: [
            if (showTarget)
              Positioned(
                left: _orientTarget.dx - 75,
                top: _orientTarget.dy - 75,
                child: Container(
                  width: 150,
                  height: 150,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: color, width: _orientCandidate != null ? 8 : 4),
                  ),
                  child: Icon(
                    _phase == _CalibPhase.orientationRemove ? Icons.check : Icons.ads_click,
                    color: color,
                    size: 40,
                  ),
                ),
              ),
            Positioned(
              top: 380,
              left: 0,
              right: 0,
              child: Column(
                children: [
                  Text(title, style: TextStyle(color: color, fontSize: 36, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 16),
                  Text(message, style: TextStyle(color: color.withValues(alpha: 0.9), fontSize: 24)),
                  if (_phase == _CalibPhase.orientationPlace && _orientError) ...[
                    const SizedBox(height: 10),
                    const Text(
                      "The camera appears to be rotated 90°. Remount it, then place the cup again.",
                      style: TextStyle(color: Colors.white70, fontSize: 18),
                    ),
                  ],
                  if (waiting) ...[
                    const SizedBox(height: 30),
                    SizedBox(
                      width: 600,
                      child: LinearProgressIndicator(
                        // Indeterminate until the camera's first status arrives.
                        value: status?.progress,
                        minHeight: 10,
                        color: color,
                        backgroundColor: Colors.white12,
                      ),
                    ),
                    if (cameraTimedOut) ...[
                      const SizedBox(height: 20),
                      const Text(
                        "The camera is not responding. Please check the ToF camera.",
                        style: TextStyle(color: Colors.redAccent, fontSize: 20),
                      ),
                    ],
                  ],
                ],
              ),
            ),
            _buildStatusMinimap(color, status),
          ],
        ),
      );
    }

    // Same box as [_buildMinimap], but plotting every object in the ToF's
    // calib_status (raw sensor coordinates).
    Widget _buildStatusMinimap(Color color, TofCalibStatus? status) {
      return Positioned(
        top: 40, left: 40,
        child: Container(
          width: 160, height: 120,
          decoration: BoxDecoration(color: Colors.white10, border: Border.all(color: Colors.white24, width: 1), borderRadius: BorderRadius.circular(4)),
          child: Stack(children: [
            const Center(child: Text("SENSOR RAW", style: TextStyle(color: Colors.white24, fontSize: 10))),
            for (final Offset o in status?.objects ?? const <Offset>[])
              Positioned(
                left: (o.dx / AppConstants.sensorWidth) * 160 - 4, top: (o.dy / AppConstants.sensorHeight) * 120 - 4,
                child: Container(width: 8, height: 8, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
              ),
          ]),
        ),
      );
    }

    Widget _buildMinimap(Color activeColor) { /* 기존 미니맵 로직 */
      return Positioned(
        top: 40, left: 40,
        child: Container(
          width: 160, height: 120,
          decoration: BoxDecoration(color: Colors.white10, border: Border.all(color: Colors.white24, width: 1), borderRadius: BorderRadius.circular(4)),
          child: Stack(children: [
            const Center(child: Text("SENSOR RAW", style: TextStyle(color: Colors.white24, fontSize: 10))),
            if (widget.currentRawPos != null) Positioned(
              left: (widget.currentRawPos!.dx / 640) * 160 - 4, top: (widget.currentRawPos!.dy / 480) * 120 - 4,
              child: Container(width: 8, height: 8, decoration: BoxDecoration(color: activeColor, shape: BoxShape.circle)),
            ),
          ]),
        ),
      );
    }
  }

  class AllErrorLinesPainter extends CustomPainter {
    final List<Offset> targets;
    final List<Offset> results;

    AllErrorLinesPainter({required this.targets, required this.results});

    @override
    void paint(Canvas canvas, Size size) {
      final paint = Paint()
        ..color = Colors.white24
        ..strokeWidth = 1.5
        ..style = PaintingStyle.stroke;

      for (int i = 0; i < targets.length; i++) {
        // 목표점과 결과점 사이에 선 긋기
        canvas.drawLine(targets[i], results[i], paint);
      }
    }

    @override
    bool shouldRepaint(CustomPainter oldDelegate) => true;
  }
