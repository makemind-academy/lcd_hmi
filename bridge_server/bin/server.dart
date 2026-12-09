import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:mcp_server/mcp_server.dart';

/// panel_bridge_server — the middle of the chain.
///
///   C firmware (panel_firmware)  ── stdio/UART ──▶  THIS bridge (mcp_server)
///       ──▶  Flutter client (mcp_client + flutter_mcp_ui_runtime)
///
/// The bridge does two jobs, and only these two:
///   1. Re-exposes the firmware's capabilities as MCP tools. A tool call from
///      the UI becomes a line request to the firmware, and the firmware's reply
///      becomes the tool result.
///   2. Serves the panel app and its screen as UI resources (`ui://app`,
///      `ui://pages/panel`). The screen is a
///      definition, not code — the client renders it, the bridge just hands it
///      over.
///
/// It owns no device logic of its own: the thermal model lives in C, the screen
/// lives in the definition. The bridge is the wire between them.
void main(List<String> args) async {
  // Relative paths below are the server folder's, wherever the server is started from.
  Directory.current = File.fromUri(Platform.script).parent.parent;
  final firmware = FirmwareLink();
  await firmware.start();

  const config = McpServerConfig(
    name: 'Panel Bridge',
    version: '1.0.1',
    capabilities: ServerCapabilities(
      tools: ToolsCapability(listChanged: true),
      resources: ResourcesCapability(listChanged: true),
    ),
  );

  final server = McpServer.createServer(config);
  final transport = McpServer.createStdioTransport().get();
  server.connect(transport);

  PanelBridge(server, firmware).register();

  // A stdio server lives as long as its client: when the client closes
  // the connection, the process ends with it.
  await transport.onClose;
  exit(0);
}

/// Talks to the C firmware over its line-delimited JSON stdio channel.
///
/// This is the host side of the "UART" link: it writes one request line and
/// waits for the matching reply line (correlated by `id`). On real hardware the
/// same code would write to a serial port instead of a child process's stdin.
class FirmwareLink {
  late final Process _proc;
  final _pending = <int, Completer<Map<String, dynamic>>>{};
  int _nextId = 1;

  Future<void> start() async {
    // CWD is bridge_server/ (the client launches us from there), so the
    // firmware binary sits one directory over.
    _proc = await Process.start(
      '../panel_firmware/panel_firmware',
      const [],
    );
    _proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_onLine);
    _proc.stderr.transform(utf8.decoder).listen((e) {
      stderr.write('[firmware] $e');
    });
  }

  void _onLine(String line) {
    if (line.trim().isEmpty) return;
    final msg = jsonDecode(line) as Map<String, dynamic>;
    final id = (msg['id'] as num).toInt();
    _pending.remove(id)?.complete(msg);
  }

  /// Invoke one firmware tool and return its `result` map (or throw on error).
  Future<Map<String, dynamic>> call(
    String tool, [
    Map<String, dynamic> args = const {},
  ]) async {
    final id = _nextId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _proc.stdin.writeln(jsonEncode({'id': id, 'tool': tool, 'args': args}));
    final reply = await completer.future;
    if (reply['ok'] != true) {
      throw Exception('firmware error: ${reply['error']}');
    }
    return (reply['result'] as Map).cast<String, dynamic>();
  }
}

/// Registers the MCP surface: tools that proxy to the firmware, and the
/// `ui://app` + `ui://pages/panel` resources that carry the screen.
class PanelBridge {
  final Server server;
  final FirmwareLink firmware;

  PanelBridge(this.server, this.firmware);

  void register() {
    _registerTools();
    _registerResources();
  }

  // ---- tools: each one is a thin proxy to the C firmware ----
  /// The panel's own identity. A screen that cannot say which machine it is
  /// bolted to is a demo; this is the first line an operator looks for.
  static const panelId = 'TH-100';
  static const station = 'Line 2 · mixer jacket';

  void _registerTools() {
    // What a screen calls when it opens. Reads, changes nothing.
    server.addTool(
      name: 'panel.state',
      description: 'Read the whole panel: temperature, setpoint, backlight',
      inputSchema: const {'type': 'object', 'properties': {}},
      handler: (args) async => _state(await _snapshot()),
    );

    // Read the live sensor value. Returns { temp } so the client binds it.
    server.addTool(
      name: 'device.get_temp',
      description: 'Read the current temperature from the panel sensor',
      inputSchema: const {'type': 'object', 'properties': {}},
      handler: (args) async {
        await firmware.call('device.get_temp');
        return _state(await _snapshot());
      },
    );

    // Nudge the setpoint by a delta and report both target and current temp.
    server.addTool(
      name: 'device.set_target',
      description: 'Set the heater target temperature',
      inputSchema: const {
        'type': 'object',
        'properties': {
          'delta': {'type': 'number'},
        },
      },
      handler: (args) async {
        final delta = (args['delta'] as num?)?.toDouble() ?? 0.0;
        final cur = await firmware.call('device.get_target');
        final target = (cur['celsius'] as num).toDouble() + delta;
        await firmware.call('device.set_target', {'celsius': target});
        return _state(await _snapshot());
      },
    );

    // Set backlight PWM (0..100). The firmware clamps to a safe range.
    server.addTool(
      name: 'panel.set_backlight',
      description: 'Set the panel backlight level (0-100)',
      inputSchema: const {
        'type': 'object',
        'properties': {
          'level': {'type': 'number'},
        },
      },
      handler: (args) async {
        final level = (args['level'] as num?)?.toDouble() ?? 70.0;
        await firmware.call('panel.set_backlight', {'level': level});
        return _state(await _snapshot());
      },
    );
  }

  CallToolResult _state(Map<String, dynamic> state) =>
      CallToolResult(content: [TextContent(text: jsonEncode(state))]);

  /// The whole panel, read from the firmware and labelled here.
  ///
  /// The screen binds labels rather than numbers: a panel that formats its own
  /// degrees would disagree with the log line beside it, and the unit belongs
  /// to the instrument, not to whoever drew the screen.
  Future<Map<String, dynamic>> _snapshot() async {
    final temp = (await firmware.call('device.get_temp'))['celsius'] as num;
    final target = (await firmware.call('device.get_target'))['celsius'] as num;
    final backlight = (await firmware.call('panel.get_backlight'))['level'] as num;
    final gap = target - temp;
    return {
      'temp': temp,
      'target': target,
      'backlight': backlight,
      'panelId': panelId,
      'station': station,
      'tempLabel': '${temp.toStringAsFixed(1)} °C',
      'targetLabel': '${target.toStringAsFixed(1)} °C',
      'backlightLabel': '${backlight.round()} %',
      // What the operator actually watches: how far off, and which way.
      'gapLabel': gap.abs() < 0.2
          ? 'at setpoint'
          : '${gap.abs().toStringAsFixed(1)} °C to ${gap > 0 ? 'go' : 'shed'}',
      'loopState': gap > 0.2
          ? 'HEATING'
          : gap < -0.2
              ? 'COOLING'
              : 'HOLDING',
      'atSetpoint': gap.abs() < 0.2,
      // The line only somebody who has commissioned a panel writes.
      'cycleRule': 'Setpoint applies on the next control cycle · '
          '100 ms loop in firmware',
    };
  }

  // ---- resources: the app, and the screen its route names ----
  void _registerResources() {
    const documents = <String, (String, String, Map<String, dynamic>)>{
      'ui://app': ('TH-100 panel', 'The panel app — route and theme',
          applicationDefinition),
      'ui://app/info': ('App Info', 'Lightweight metadata (spec 11.6)',
          appInfoDefinition),
      'ui://pages/panel': ('Panel HMI', 'Temperature control screen definition',
          panelDefinition),
    };
    documents.forEach((uri, spec) {
      final (name, description, document) = spec;
      server.addResource(
        uri: uri,
        name: name,
        description: description,
        mimeType: 'application/json',
        handler: (requestedUri, params) async => ReadResourceResult(
          contents: [
            ResourceContentInfo(
              uri: requestedUri,
              mimeType: 'application/json',
              text: jsonEncode(document),
            ),
          ],
        ),
      );
    });
  }
}

/// The panel, as MCP UI DSL. No GUI code, no widget classes: every value is
/// bound to state and every action calls a tool that reaches the firmware.
/// Change a label or a tool name here and the panel changes with no reflash.
///
/// It is an `application` with one route rather than a loose page, because the
/// colours belong to the instrument and are declared once — a second screen on
/// the same machine inherits them instead of restating them.
const _ink = '{{theme.color.onSurface}}';
const _muted = '{{theme.color.onSurfaceVariant}}';
const _accent = '{{theme.color.primary}}';
const _hair = '{{theme.color.outline}}';
const _surface = '{{theme.color.surface}}';
const _canvas = '{{theme.color.surfaceContainerHighest}}';
const _mono = 'JetBrainsMono';

/// An instrument panel behind glass: dark, high contrast, one warm accent for
/// the loop that is doing work.
const Map<String, dynamic> _panelTheme = {
  'mode': 'dark',
  'color': {
    'primary': '#e8934a',
    'onPrimary': '#20120a',
    'primaryContainer': '#3a2415',
    'onPrimaryContainer': '#ffe2cd',
    'surface': '#151b21',
    'onSurface': '#e9f0f5',
    'surfaceContainerHighest': '#0b1014',
    'onSurfaceVariant': '#8fa0ad',
    'outline': '#23303a',
    'outlineVariant': '#1a242c',
    'error': '#e2685c',
    'onError': '#2a0b08',
    'warning': '#e0a33c',
    'onWarning': '#241a05',
    'inverseSurface': '#e9f0f5',
    'inverseOnSurface': '#151b21',
  },
  'spacing': {
    'xxs': 2, 'xs': 4, 'sm': 8, 'md': 16, 'lg': 24, 'xl': 32, '2xl': 48,
  },
  'shape': {
    'none': 0, 'extraSmall': 4, 'small': 8, 'medium': 12, 'large': 16,
    'extraLarge': 28, 'full': 999,
  },
  'fonts': {
    'JetBrainsMono': {'source': 'asset', 'family': 'JetBrainsMono'},
  },
};

const Map<String, dynamic> _initialState = {
  'temp': 22.0,
  'target': 22.0,
  'backlight': 70,
  'panelId': '',
  'station': '',
  'tempLabel': '—',
  'targetLabel': '—',
  'backlightLabel': '—',
  'gapLabel': '',
  'loopState': '',
  'atSetpoint': false,
  'cycleRule': '',
};

const Map<String, dynamic> applicationDefinition = {
  'type': 'application',
  'version': '1.3',
  'id': 'panel.th100.hmi',
  'title': 'TH-100 panel',
  'description': 'Temperature control for one jacketed vessel.',
  'theme': _panelTheme,
  'initialRoute': '/panel',
  'routes': {'/panel': 'ui://pages/panel'},
  'state': {'initial': _initialState},
  'onInit': {'type': 'tool', 'tool': 'panel.state', 'params': {}},
};

/// Spec 11.6 — what a launcher shows before loading anything.
const Map<String, dynamic> appInfoDefinition = {
  'id': 'panel.th100.hmi',
  'title': 'TH-100 panel',
  'description': 'Temperature control for one jacketed vessel.',
  'version': '1.0.0',
  'publisher': {'name': 'Panel maker'},
};


const Map<String, dynamic> panelDefinition = {
  'type': 'page',
  'metadata': {'title': 'Temperature Control'},
  'onInit': {'type': 'tool', 'tool': 'panel.state', 'params': {}},
  'state': {'initial': _initialState},
  'content': {
    'type': 'container',
    'decoration': {'color': _canvas},
    'padding': {'all': 22},
    'child': {
      'type': 'linear',
      'direction': 'vertical',
      'gap': 16,
      'crossAxisAlignment': 'stretch',
      'children': [
        // Which machine this glass is bolted to, and what the loop is doing.
        {
          'type': 'linear',
          'direction': 'horizontal',
          'crossAxisAlignment': 'center',
          'children': [
            {
              'type': 'linear',
              'direction': 'vertical',
              'gap': 3,
              'children': [
                {
                  'type': 'text',
                  'content': '{{panelId}}',
                  'style': {
                    'fontSize': 13,
                    'fontFamily': _mono,
                    'color': _muted,
                    'letterSpacing': 2.0
                  },
                },
                {
                  'type': 'text',
                  'content': '{{station}}',
                  'style': {
                    'fontSize': 19,
                    'fontWeight': 'bold',
                    'color': _ink
                  },
                },
              ],
            },
            {'type': 'spacer'},
            {
              'type': 'container',
              'padding': {
                'left': 12,
                'right': 12,
                'top': 6,
                'bottom': 6
              },
              'decoration': {
                'color': '{{theme.color.primaryContainer}}',
                'borderRadius': 999,
              },
              'child': {
                'type': 'text',
                'content': '{{loopState}}',
                'style': {
                  'fontSize': 12,
                  'fontFamily': _mono,
                  'color': '{{theme.color.onPrimaryContainer}}',
                  'letterSpacing': 1.6
                },
              },
            },
          ],
        },
        // The reading, and how far it is from where it was asked to be.
        {
          'type': 'container',
          'padding': {'all': 20},
          'decoration': {
            'color': _surface,
            'borderRadius': 14,
            'border': {'color': _hair, 'width': 1},
          },
          'child': {
            'type': 'linear',
            'direction': 'horizontal',
            'crossAxisAlignment': 'end',
            'children': [
              {
                'type': 'linear',
                'direction': 'vertical',
                'gap': 4,
                'children': [
                  {
                    'type': 'text',
                    'content': 'PROCESS',
                    'style': {
                      'fontSize': 11,
                      'color': _muted,
                      'letterSpacing': 1.8
                    },
                  },
                  {
                    'type': 'text',
                    'content': '{{tempLabel}}',
                    'style': {
                      'fontSize': 58,
                      'fontFamily': _mono,
                      'fontWeight': 'bold',
                      'color': _ink
                    },
                  },
                ],
              },
              {'type': 'spacer'},
              {
                'type': 'linear',
                'direction': 'vertical',
                'gap': 6,
                'crossAxisAlignment': 'end',
                'children': [
                  {
                    'type': 'text',
                    'content': 'SETPOINT {{targetLabel}}',
                    'style': {
                      'fontSize': 14,
                      'fontFamily': _mono,
                      'color': _accent
                    },
                  },
                  {
                    'type': 'text',
                    'content': '{{gapLabel}}',
                    'style': {'fontSize': 14, 'color': _muted},
                  },
                ],
              },
            ],
          },
        },
        // The two things an operator is allowed to change, each saying what it
        // will do rather than which direction it points.
        {
          'type': 'linear',
          'direction': 'horizontal',
          'gap': 10,
          'children': [
            {
              'type': 'expanded',
              'child': {
                'type': 'button',
                'label': 'Setpoint −1 °C',
                'variant': 'outlined',
                'onTap': {
                  'type': 'tool',
                  'tool': 'device.set_target',
                  'params': {'delta': -1},
                },
              },
            },
            {
              'type': 'expanded',
              'child': {
                'type': 'button',
                'label': 'Setpoint +1 °C',
                'variant': 'filled',
                'onTap': {
                  'type': 'tool',
                  'tool': 'device.set_target',
                  'params': {'delta': 1},
                },
              },
            },
          ],
        },
        // The panel's own housekeeping, which is not the process.
        {
          'type': 'container',
          'padding': {'all': 18},
          'decoration': {
            'color': _surface,
            'borderRadius': 14,
            'border': {'color': _hair, 'width': 1},
          },
          'child': {
            'type': 'linear',
            'direction': 'vertical',
            'gap': 10,
            'children': [
              {
                'type': 'text',
                'content': 'PANEL',
                'style': {
                  'fontSize': 11,
                  'color': _muted,
                  'letterSpacing': 1.8
                },
              },
              {
                'type': 'linear',
                'direction': 'horizontal',
                'crossAxisAlignment': 'center',
                'children': [
                  {
                    'type': 'text',
                    'content': 'Backlight',
                    'style': {'fontSize': 13, 'color': _muted},
                  },
                  {'type': 'spacer'},
                  {
                    'type': 'text',
                    'content': '{{backlightLabel}}',
                    'style': {
                      'fontSize': 15,
                      'fontFamily': _mono,
                      'color': _ink
                    },
                  },
                  {
                    'type': 'container',
                    'padding': {'left': 14},
                    'child': {
                      'type': 'button',
                      'label': 'Dim 30 %',
                      'variant': 'outlined',
                      'onTap': {
                        'type': 'tool',
                        'tool': 'panel.set_backlight',
                        'params': {'level': 30},
                      },
                    },
                  },
                  {
                    'type': 'container',
                    'padding': {'left': 8},
                    'child': {
                      'type': 'button',
                      'label': 'Bright 90 %',
                      'variant': 'outlined',
                      'onTap': {
                        'type': 'tool',
                        'tool': 'panel.set_backlight',
                        'params': {'level': 90},
                      },
                    },
                  },
                ],
              },
            ],
          },
        },
        {'type': 'spacer'},
        {
          'type': 'linear',
          'direction': 'horizontal',
          'crossAxisAlignment': 'center',
          'children': [
            {
              'type': 'text',
              'content': '{{cycleRule}}',
              'style': {'fontSize': 12, 'color': _muted},
            },
            {'type': 'spacer'},
            {
              'type': 'text',
              'content': 'real-time loop in firmware (C) · screen is a definition',
              'style': {'fontSize': 12, 'color': _muted},
            },
          ],
        },
      ],
    },
  },
};
