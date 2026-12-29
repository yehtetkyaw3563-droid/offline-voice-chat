import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:nearby_connections/nearby_connections.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:record/record.dart';

void main() {
  runApp(const OfflineChatApp());
}

class OfflineChatApp extends StatelessWidget {
  const OfflineChatApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Offline Voice Chat',
      theme: ThemeData(
        colorSchemeSeed: Colors.teal,
        useMaterial3: true,
      ),
      home: const ChatHomePage(),
    );
  }
}

class ChatMessage {
  ChatMessage({
    required this.sender,
    required this.isMe,
    required this.time,
    this.text,
    this.audioPath,
  });

  final String sender;
  final bool isMe;
  final String time;
  final String? text;
  final String? audioPath;
}

class ChatHomePage extends StatefulWidget {
  const ChatHomePage({super.key});

  @override
  State<ChatHomePage> createState() => _ChatHomePageState();
}

class _ChatHomePageState extends State<ChatHomePage> {
  static const String _serviceId = 'com.offlinechat.app.p2p';
  final Strategy _strategy = Strategy.P2P_CLUSTER;

  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _msgController = TextEditingController();
  final AudioRecorder _recorder = AudioRecorder();
  final AudioPlayer _player = AudioPlayer();

  String _myName = '';
  bool _isActive = false;
  bool _isRecording = false;
  String? _currentRecordPath;
  String? _playingPath;

  final Map<String, String> _connectedDevices = {};
  final Map<int, String> _incomingFilePaths = {};
  final List<ChatMessage> _messages = [];

  @override
  void initState() {
    super.initState();
    _player.onPlayerComplete.listen((_) {
      if (mounted) {
        setState(() => _playingPath = null);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _askDisplayName());
  }

  @override
  void dispose() {
    Nearby().stopAllEndpoints();
    _nameController.dispose();
    _msgController.dispose();
    _recorder.dispose();
    _player.dispose();
    super.dispose();
  }

  String _nowLabel() {
    final now = DateTime.now();
    final h = now.hour.toString().padLeft(2, '0');
    final m = now.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  Future<void> _askDisplayName() async {
    final result = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('နာမည် ထည့်ပါ'),
        content: TextField(
          controller: _nameController,
          decoration: const InputDecoration(
            hintText: 'ဥပမာ - Ko Aye',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () {
              final text = _nameController.text.trim();
              if (text.isNotEmpty) {
                Navigator.of(ctx).pop(text);
              }
            },
            child: const Text('စတင်မည်'),
          ),
        ],
      ),
    );
    if (result != null && mounted) {
      setState(() => _myName = result);
    }
  }

  Future<bool> _ensurePermissions() async {
    final statuses = await [
      Permission.bluetoothScan,
      Permission.bluetoothAdvertise,
      Permission.bluetoothConnect,
      Permission.nearbyWifiDevices,
      Permission.locationWhenInUse,
      Permission.microphone,
    ].request();

    final denied = statuses.values.any((s) => s.isPermanentlyDenied);
    if (denied && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Settings ထဲမှာ Bluetooth, Location နဲ့ Mic ခွင့်ပြုချက် ဖွင့်ပေးပါ။')),
      );
      return false;
    }
    return true;
  }

  Future<void> _toggleNearby() async {
    if (_myName.isEmpty) {
      await _askDisplayName();
      if (_myName.isEmpty) return;
    }

    if (_isActive) {
      await Nearby().stopAdvertising();
      await Nearby().stopDiscovery();
      await Nearby().stopAllEndpoints();
      setState(() {
        _isActive = false;
        _connectedDevices.clear();
      });
      return;
    }

    final ok = await _ensurePermissions();
    if (!ok) return;

    await Nearby().startAdvertising(
      _myName,
      _strategy,
      serviceId: _serviceId,
      onConnectionInitiated: _onConnectionInitiated,
      onConnectionResult: _onConnectionResult,
      onDisconnected: _onDisconnected,
    );

    await Nearby().startDiscovery(
      _myName,
      _strategy,
      serviceId: _serviceId,
      onEndpointFound: (endpointId, endpointName, serviceId) {
        Nearby().requestConnection(
          _myName,
          endpointId,
          onConnectionInitiated: _onConnectionInitiated,
          onConnectionResult: _onConnectionResult,
          onDisconnected: _onDisconnected,
        );
      },
      onEndpointLost: (_) {},
    );

    setState(() => _isActive = true);
  }

  void _onConnectionInitiated(String endpointId, ConnectionInfo info) {
    Nearby().acceptConnection(
      endpointId,
      onPayLoadRecieved: (id, payload) async {
        if (payload.type == PayloadType.BYTES && payload.bytes != null) {
          final decoded = jsonDecode(utf8.decode(payload.bytes!)) as Map<String, dynamic>;
          setState(() {
            _messages.add(
              ChatMessage(
                sender: (decoded['senderName'] as String?) ?? info.endpointName,
                isMe: false,
                time: (decoded['timestamp'] as String?) ?? _nowLabel(),
                text: decoded['text'] as String?,
              ),
            );
          });
        } else if (payload.type == PayloadType.FILE && payload.uri != null) {
          _incomingFilePaths[payload.id] = payload.uri!;
        }
      },
      onPayloadTransferUpdate: (id, update) async {
        if (update.status == PayloadStatus.SUCCESS &&
            _incomingFilePaths.containsKey(update.id)) {
          final uri = _incomingFilePaths.remove(update.id)!;
          final dir = await getApplicationDocumentsDirectory();
          final target = '${dir.path}/voice_in_${DateTime.now().millisecondsSinceEpoch}.m4a';
          final copied = await Nearby().copyFileAndDeleteOriginal(uri, target);
          if (copied && mounted) {
            setState(() {
              _messages.add(
                ChatMessage(
                  sender: _connectedDevices[id] ?? info.endpointName,
                  isMe: false,
                  time: _nowLabel(),
                  audioPath: target,
                ),
              );
            });
          }
        }
      },
    );
  }

  void _onConnectionResult(String endpointId, Status status) {
    if (status == Status.CONNECTED && mounted) {
      setState(() {
        _connectedDevices[endpointId] = 'ဖုန်း (${endpointId.substring(0, 4)})';
      });
    }
  }

  void _onDisconnected(String endpointId) {
    if (mounted) {
      setState(() => _connectedDevices.remove(endpointId));
    }
  }

  Future<void> _sendText() async {
    final text = _msgController.text.trim();
    if (text.isEmpty || _connectedDevices.isEmpty) return;

    final time = _nowLabel();
    final bytes = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'senderName': _myName,
          'timestamp': time,
          'text': text,
        }),
      ),
    );

    for (final endpointId in _connectedDevices.keys) {
      await Nearby().sendBytesPayload(endpointId, bytes);
    }

    _msgController.clear();
    setState(() {
      _messages.add(
        ChatMessage(
          sender: _myName,
          isMe: true,
          time: time,
          text: text,
        ),
      );
    });
  }

  Future<void> _toggleRecord() async {
    if (_connectedDevices.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('အနီးနားက ဖုန်းတစ်လုံးနဲ့ အရင်ချိတ်ဆက်ပါ။')),
      );
      return;
    }

    if (!_isRecording) {
      if (!await _recorder.hasPermission()) return;
      final dir = await getApplicationDocumentsDirectory();
      final path = '${dir.path}/voice_out_${DateTime.now().millisecondsSinceEpoch}.m4a';
      await _recorder.start(
        const RecordConfig(
          encoder: AudioEncoder.aacLc,
          bitRate: 32000,
          sampleRate: 16000,
        ),
        path: path,
      );
      setState(() {
        _isRecording = true;
        _currentRecordPath = path;
      });
    } else {
      final path = await _recorder.stop() ?? _currentRecordPath;
      setState(() => _isRecording = false);
      if (path != null && File(path).existsSync()) {
        for (final endpointId in _connectedDevices.keys) {
          await Nearby().sendFilePayload(endpointId, path);
        }
        setState(() {
          _messages.add(
            ChatMessage(
              sender: _myName,
              isMe: true,
              time: _nowLabel(),
              audioPath: path,
            ),
          );
        });
      }
    }
  }

  Future<void> _togglePlay(String path) async {
    if (_playingPath == path) {
      await _player.stop();
      setState(() => _playingPath = null);
    } else {
      await _player.play(DeviceFileSource(path));
      setState(() => _playingPath = path);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('Offline Chat (${_connectedDevices.length})'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: FilledButton.tonal(
              onPressed: _toggleNearby,
              child: Text(_isActive ? 'ပိတ်မည်' : 'Scan / Host'),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          if (_isActive)
            Container(
              width: double.infinity,
              color: Colors.teal.shade50,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Text(
                _connectedDevices.isEmpty
                    ? 'အနီးနားက ဖုန်းများကို ရှာဖွေနေသည်...'
                    : 'ချိတ်ဆက်ထားသော ဖုန်း: ${_connectedDevices.length} လုံး',
              ),
            ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: _messages.length,
              itemBuilder: (ctx, i) {
                final msg = _messages[i];
                return Align(
                  alignment: msg.isMe ? Alignment.centerRight : Alignment.centerLeft,
                  child: Card(
                    color: msg.isMe ? Colors.teal.shade100 : Colors.grey.shade200,
                    margin: const EdgeInsets.symmetric(vertical: 4),
                    child: Padding(
                      padding: const EdgeInsets.all(10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${msg.sender} • ${msg.time}',
                            style: const TextStyle(fontSize: 11, color: Colors.black54),
                          ),
                          const SizedBox(height: 4),
                          if (msg.text != null) Text(msg.text!),
                          if (msg.audioPath != null)
                            InkWell(
                              onTap: () => _togglePlay(msg.audioPath!),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    _playingPath == msg.audioPath
                                        ? Icons.stop_circle
                                        : Icons.play_circle_fill,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    _playingPath == msg.audioPath ? 'ရပ်မည်' : 'အသံဖိုင် နားထောင်မည်',
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Row(
                children: [
                  IconButton.filled(
                    style: IconButton.styleFrom(
                      backgroundColor: _isRecording ? Colors.red : Colors.teal,
                    ),
                    onPressed: _toggleRecord,
                    icon: Icon(_isRecording ? Icons.stop : Icons.mic),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _msgController,
                      decoration: const InputDecoration(
                        hintText: 'စာရိုက်ပါ...',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filled(
                    onPressed: _sendText,
                    icon: const Icon(Icons.send),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
