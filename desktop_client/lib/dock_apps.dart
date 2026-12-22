part of 'main.dart';

class _DockDrag {
  const _DockDrag(this.section);
  final String section;
}

extension _DockApps on _DesktopHomeState {
  DesktopProtocol? get _nativeDesktop => switch (_status?['platform']) {
    'macos' => DesktopProtocol.mac,
    'linux' when _status?['nativeDesktop'] != false => DesktopProtocol.linux,
    'windows' => DesktopProtocol.windows,
    _ => null,
  };

  bool _available(String id) {
    if (_windowsHost) {
      return const {
        'apps',
        'servers',
        'remote-desktop',
        'music',
        'system',
      }.contains(id);
    }
    return id != 'remote-desktop' ||
        (_api != null &&
            (_nativeDesktop != null || _openSections.value.contains(id)));
  }

  List<String> get _pinned => _dockOrder
      .where(
        (id) =>
            _available(id) &&
            (!_grouped.contains(id) || _openSections.value.contains(id)),
      )
      .toList();

  Future<void> _moveApp(String id, bool intoApps, [String? target]) async {
    // The Apps button itself is always on the Dock; it never joins its panel.
    if (id == _dockAppsId && intoApps) return;
    _updateDesktop(() {
      if (intoApps) {
        _grouped.add(id);
      } else {
        _grouped.remove(id);
        _appsVisible = false;
      }
      if (target != id) {
        final index = target == null
            ? _dockOrder.length - 1
            : _dockOrder.indexOf(target);
        _dockOrder.remove(id);
        _dockOrder.insert(index, id);
      }
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('ui.dockOrder', _dockOrder);
    await prefs.setStringList('ui.dockApps', _grouped.toList());
  }

  Widget _dropZone(Widget child, bool grouped, [String? target]) =>
      DragTarget<_DockDrag>(
        onAcceptWithDetails: (drop) =>
            _moveApp(drop.data.section, grouped, target),
        builder: (_, pending, _) => DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(15),
            color: pending.isEmpty ? null : const Color(0x66358fff),
          ),
          child: child,
        ),
      );

  Widget _appsButton() {
    // Other 58 px Dock assets have about 47 px of visible artwork.
    final icon = Container(
      key: const ValueKey('apps-artwork'),
      width: 47,
      height: 47,
      padding: const EdgeInsets.all(7),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        color: const Color(0xfffafafa),
        boxShadow: const [
          BoxShadow(color: Colors.black26, blurRadius: 4, offset: Offset(0, 2)),
        ],
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          Container(
            height: 7,
            decoration: BoxDecoration(
              color: const Color(0xffc3c5c9),
              borderRadius: BorderRadius.circular(5),
            ),
            alignment: Alignment.centerLeft,
            child: const Icon(Icons.search, size: 7, color: Colors.white),
          ),
          for (final row in const [
            [0xff00adf5, 0xff19cd62, 0xfffd416a],
            [0xffffbf00, 0xff9459ee, 0xff999999],
          ])
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                for (final color in row)
                  Container(
                    width: 10,
                    height: 9,
                    decoration: BoxDecoration(
                      color: Color(color),
                      borderRadius: BorderRadius.circular(2.5),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
    return Draggable<_DockDrag>(
      key: const ValueKey('dock-apps'),
      data: const _DockDrag(_dockAppsId),
      maxSimultaneousDrags: 1,
      feedback: Material(type: MaterialType.transparency, child: icon),
      child: TapRegion(
        groupId: _dockOrder,
        child: _dropZone(
          SizedBox(
            width: 66,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Tooltip(
                  message: 'Apps',
                  child: SizedBox.square(
                    dimension: 58,
                    child: IconButton(
                      style: IconButton.styleFrom(
                        side: BorderSide.none,
                        padding: EdgeInsets.zero,
                        backgroundColor: Colors.transparent,
                        disabledBackgroundColor: Colors.transparent,
                      ),
                      onPressed: () =>
                          _updateDesktop(() => _appsVisible = !_appsVisible),
                      icon: icon,
                    ),
                  ),
                ),
                const SizedBox(height: 6),
              ],
            ),
          ),
          true,
        ),
      ),
    );
  }

  Widget _appsPanel() {
    final ids = _dockOrder
        .where((id) => _grouped.contains(id) && _available(id))
        .toList();
    return TapRegion(
      groupId: _dockOrder,
      onTapOutside: (_) => _updateDesktop(() => _appsVisible = false),
      child: Material(
        elevation: 12,
        borderRadius: BorderRadius.circular(22),
        color: Theme.of(context).colorScheme.surface.withValues(alpha: .97),
        child: _dropZone(
          Container(
            width: min(472.0, MediaQuery.sizeOf(context).width - 32),
            padding: const EdgeInsets.all(16),
            constraints: BoxConstraints(
              maxHeight: max(120, MediaQuery.sizeOf(context).height - 155),
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'Apps',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    runSpacing: 10,
                    alignment: WrapAlignment.center,
                    children: [
                      for (final id in ids) _appTile(id, grouped: true),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _english(context)
                        ? 'Drag apps between Apps and the Dock'
                        : '拖动图标可在 Apps 和 Dock 之间移动',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          true,
        ),
      ),
    );
  }

  Widget _appTile(String id, {required bool grouped}) {
    final app = _DesktopLayout._apps.firstWhere((a) => a.section == id);
    final running = _openSections.value.contains(id);
    final title = id == 'remote-desktop' && _english(context)
        ? 'Remote desktop'
        : _ui(context, app.title);
    final enabled =
        _activeServer != null ||
        running ||
        const {'servers', 'system', 'music'}.contains(id);
    void launch() {
      if (_appsVisible) _updateDesktop(() => _appsVisible = false);
      if (id == 'remote-desktop') {
        _desktopWindows.currentState?.openRemoteDesktop(direct: _nativeDesktop);
      } else {
        _openSection(id);
      }
    }

    final icon = id == 'remote-desktop'
        ? Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              gradient: const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xff46baff), Color(0xff1456ce)],
              ),
            ),
            child: Icon(app.icon, size: 32, color: Colors.white),
          )
        : Image.asset(
            'assets/macos-icons/${id == 'music' ? 'audio' : id}.png',
            width: 58,
            height: 58,
            errorBuilder: (_, _, _) => Icon(app.icon, size: 26),
          );
    final prefix = grouped ? 'apps' : 'dock';
    return Draggable<_DockDrag>(
      key: ValueKey('$prefix-$id'),
      data: _DockDrag(id),
      maxSimultaneousDrags: 1,
      feedback: Material(type: MaterialType.transparency, child: icon),
      child: _dropZone(
        _dockContextMenu(
          section: id,
          open: enabled ? launch : null,
          hide: () => _desktopWindows.currentState?.hideSection(id),
          quit: () => _desktopWindows.currentState?.quitSection(id),
          child: SizedBox(
            width: grouped ? 110 : 66,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Tooltip(
                  message: title,
                  child: SizedBox.square(
                    key: grouped ? null : _dockTargets[id],
                    dimension: 58,
                    child: IconButton(
                      style: IconButton.styleFrom(
                        side: BorderSide.none,
                        padding: EdgeInsets.zero,
                        backgroundColor: Colors.transparent,
                        disabledBackgroundColor: Colors.transparent,
                      ),
                      onPressed: enabled ? launch : null,
                      icon: icon,
                    ),
                  ),
                ),
                const SizedBox(height: 1),
                if (grouped)
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  )
                else
                  _dockDot('dock-indicator-$id', running),
              ],
            ),
          ),
        ),
        grouped,
        id,
      ),
    );
  }
}
