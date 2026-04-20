import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../constants/app_constants.dart';

class WelcomeTour {
  static const _key = 'welcome_tour_done_v1';

  static Future<void> showIfNeeded(BuildContext context) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_key) == true) return;
    if (!context.mounted) return;
    await prefs.setBool(_key, true);
    if (!context.mounted) return;
    await showGeneralDialog(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.transparent,
      pageBuilder: (ctx, _, __) => const _TourOverlay(),
    );
  }
}

// ── Step data ──────────────────────────────────────────────────────────────

class _Step {
  final IconData icon;
  final String title;
  final String desc;
  final Color color;
  const _Step(this.icon, this.title, this.desc, this.color);
}

const _steps = [
  _Step(Icons.home_outlined,    'Home',     'Your dashboard — see all channels\nand scenes at a glance.',              AppColors.primary),
  _Step(Icons.grid_view_rounded,'Channels', 'Add and manage your smart plug\nchannels here.',                         AppColors.primaryMid),
  _Step(Icons.power_outlined,   'Devices',  'Control individual plugs and\nmonitor their state.',                     Color(0xFF7B84F7)),
  _Step(Icons.nightlight_round, 'Scenes',   'Create scenes to automate\nmultiple devices at once.',                  AppColors.pink),
  _Step(Icons.people_outline,   'Users',    'Invite family members and\nmanage their permissions.',                   AppColors.orange),
];

// ── Overlay ────────────────────────────────────────────────────────────────

class _TourOverlay extends StatefulWidget {
  const _TourOverlay();
  @override
  State<_TourOverlay> createState() => _TourOverlayState();
}

class _TourOverlayState extends State<_TourOverlay>
    with SingleTickerProviderStateMixin {
  int _step = -1; // -1 = welcome card
  late final AnimationController _ctrl;
  late Animation<double> _fade;
  late Animation<Offset> _slide;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 350));
    _rebuildAnims();
    _ctrl.forward();
  }

  void _rebuildAnims() {
    _fade  = CurvedAnimation(parent: _ctrl, curve: Curves.easeOut);
    _slide = Tween<Offset>(begin: const Offset(0, 0.07), end: Offset.zero)
        .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeOut));
  }

  Future<void> _next() async {
    await _ctrl.reverse();
    setState(() => _step++);
    _rebuildAnims();
    _ctrl.forward();
  }

  @override
  void dispose() { _ctrl.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.black.withOpacity(0.52),
      child: SafeArea(
        child: Stack(children: [
          // Highlighted bottom nav
          if (_step >= 0)
            Positioned(
              left: 0, right: 0, bottom: 0,
              child: _NavHighlight(activeIndex: _step),
            ),

          // Arrow pointing down to nav (only during step cards)
          if (_step >= 0)
            Positioned(
              bottom: 90,
              left: 0, right: 0,
              child: FadeTransition(
                opacity: _fade,
                child: const Icon(Icons.arrow_downward_rounded,
                    color: Colors.white, size: 32),
              ),
            ),

          // Card
          Center(
            child: FadeTransition(
              opacity: _fade,
              child: SlideTransition(
                position: _slide,
                child: _step == -1
                    ? _WelcomeCard(onNext: _next)
                    : _StepCard(
                        step: _steps[_step],
                        index: _step,
                        total: _steps.length,
                        isLast: _step == _steps.length - 1,
                        onNext: _next,
                        onDone: () => Navigator.of(context).pop(),
                      ),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

// ── Welcome card ───────────────────────────────────────────────────────────

class _WelcomeCard extends StatelessWidget {
  final VoidCallback onNext;
  const _WelcomeCard({required this.onNext});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 32),
      padding: const EdgeInsets.fromLTRB(28, 32, 28, 20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
        boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 24, offset: Offset(0, 8))],
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: 64, height: 64,
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0xFF7B84F7), Color(0xFFE46BBE)],
              begin: Alignment.topLeft, end: Alignment.bottomRight,
            ),
            borderRadius: BorderRadius.circular(20),
          ),
          child: const Icon(Icons.home_outlined, color: Colors.white, size: 34),
        ),
        const SizedBox(height: 20),
        const Text('Welcome to Apsis Smart Home!',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.primaryDark, fontSize: 19, fontWeight: FontWeight.w800)),
        const SizedBox(height: 12),
        const Text("Let's take a quick tour so you know\nexactly where everything is.",
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textLight, fontSize: 14, height: 1.5)),
        const SizedBox(height: 28),
        SizedBox(
          width: double.infinity, height: 48,
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: const LinearGradient(colors: [Color(0xFF7B84F7), Color(0xFFE46BBE)]),
              borderRadius: BorderRadius.circular(30),
            ),
            child: ElevatedButton(
              onPressed: onNext,
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.transparent, shadowColor: Colors.transparent,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(30)),
              ),
              child: const Text("Let's Go  →",
                  style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w600)),
            ),
          ),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Skip tour', style: TextStyle(color: AppColors.textLight, fontSize: 13)),
        ),
      ]),
    );
  }
}

// ── Step card ──────────────────────────────────────────────────────────────

class _StepCard extends StatelessWidget {
  final _Step step;
  final int index, total;
  final bool isLast;
  final VoidCallback onNext, onDone;
  const _StepCard({
    required this.step, required this.index, required this.total,
    required this.isLast, required this.onNext, required this.onDone,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 32),
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
        boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 24, offset: Offset(0, 8))],
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        // Progress dots
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: List.generate(total, (i) => AnimatedContainer(
            duration: const Duration(milliseconds: 250),
            margin: const EdgeInsets.symmetric(horizontal: 3),
            width: i == index ? 20 : 8, height: 8,
            decoration: BoxDecoration(
              color: i == index ? step.color : const Color(0xFFDDDDDD),
              borderRadius: BorderRadius.circular(4),
            ),
          )),
        ),
        const SizedBox(height: 20),
        Container(
          width: 56, height: 56,
          decoration: BoxDecoration(
            color: step.color.withOpacity(0.12),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Icon(step.icon, color: step.color, size: 28),
        ),
        const SizedBox(height: 14),
        Text(step.title,
            style: TextStyle(color: step.color, fontSize: 20, fontWeight: FontWeight.w800)),
        const SizedBox(height: 10),
        Text(step.desc,
            textAlign: TextAlign.center,
            style: const TextStyle(color: AppColors.textLight, fontSize: 14, height: 1.5)),
        const SizedBox(height: 22),
        SizedBox(
          width: double.infinity, height: 46,
          child: ElevatedButton(
            onPressed: isLast ? onDone : onNext,
            style: ElevatedButton.styleFrom(
              backgroundColor: step.color, elevation: 0,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(30)),
            ),
            child: Text(isLast ? 'Get Started!' : 'Next  →',
                style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w600)),
          ),
        ),
      ]),
    );
  }
}

// ── Bottom nav highlight ───────────────────────────────────────────────────

class _NavHighlight extends StatelessWidget {
  final int activeIndex;
  const _NavHighlight({required this.activeIndex});

  static const _icons = [
    Icons.home_outlined, Icons.grid_view_rounded,
    Icons.power_outlined, Icons.nightlight_round, Icons.people_outline,
  ];
  static const _colors = [
    AppColors.primary, AppColors.primaryMid,
    Color(0xFF7B84F7), AppColors.pink, AppColors.orange,
  ];

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        boxShadow: const [BoxShadow(color: Color(0x22000000), blurRadius: 12)],
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: List.generate(_icons.length, (i) {
          final active = i == activeIndex;
          return AnimatedContainer(
            duration: const Duration(milliseconds: 250),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: active ? _colors[i].withOpacity(0.14) : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
              border: active ? Border.all(color: _colors[i], width: 1.5) : null,
            ),
            child: Icon(_icons[i],
                color: active ? _colors[i] : const Color(0xFFCCCCCC), size: 26),
          );
        }),
      ),
    );
  }
}
