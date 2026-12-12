import '../agent.dart' show portFallbackRange;
import '../config/model.dart' show defaultAgentPort;
import '../doctor.dart' show StatusProbe, probeAgentStatus;

/// Wartet nach dem Start, bis der Agent auf einem seiner Ports antwortet.
/// Erst dann gilt er als gestartet: ein Prozess, der gleich wieder endet,
/// sähe sonst wie ein Erfolg aus.
Future<bool> warteAufAgent({
  StatusProbe probe = probeAgentStatus,
  Duration hoechstens = const Duration(seconds: 20),
  Duration takt = const Duration(milliseconds: 300),
}) async {
  final uhr = Stopwatch()..start();
  do {
    final antworten = await Future.wait(<Future<Map<String, Object?>?>>[
      for (var i = 0; i < portFallbackRange; i++) probe(defaultAgentPort + i),
    ]);
    if (antworten.any((a) => a != null)) return true;
    await Future<void>.delayed(takt);
  } while (uhr.elapsed < hoechstens);
  return false;
}
