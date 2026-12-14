import 'dart:async';

import 'dart:typed_data';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:socket_io_client/socket_io_client.dart' as io;

import 'guided.dart';
import 'models.dart';

/// Something the server pushed. Names are the SDK's own: `connect`, `disconnect`, `ready`, `message`,
/// `typing`, `read`, `agents`, `status`, `linkpreview`, `start`, `chunk`, `lang_suggest` (the one-time offer to read
/// replies in the customer's language), `translation` (that choice changed), and `call_ringing`, `call_queued`, `call_accepted`
/// and `call_ended`, and `agent_request` (the AI agent asks the app to show a screen or run an action), and the live voice
/// session's `voice_ready`, `voice_state`, `voice_transcript`, `voice_audio` (`data['pcm']` is the speech as bytes),
/// `voice_interrupted`, `voice_ended` and `voice_error`.
class KerabieEvent {
  const KerabieEvent(this.name, [this.data = const {}]);

  final String name;
  final Map<String, dynamic> data;
}

/// The live connection to the inbox. [SocketIoRealtime] is the real one; tests use a fake.
abstract class KerabieRealtime {
  Stream<KerabieEvent> get events;
  bool get isConnected;

  void connect({
    required String baseUrl,
    required int orgId,
    required String sessionId,
    required String appName,
    required String appVersion,
    required String appBuild,
    KerabieUser? user,
  });

  /// A null [conversationId] starts a new conversation; the server creates it and echoes the message back.
  /// An attachment goes as its [attachmentType] (`image` or `file`) and the key the upload returned.
  /// A [choice] marks a tap on a guided flow's button; [body] is then the button's label.
  ///
  /// [agent] is what the AI agent needs: the signed-in customer's token and the screens and actions the app offers.
  void sendMessage({int? conversationId, required String body, String? attachmentType, String? attachmentKey, String? attachmentName, KerabieChoice? choice, Map<String, dynamic>? agent});

  /// The app's answer to the AI agent's request for a screen or action: [result], or [error] when it could not.
  void answerAgent(String requestId, {String? result, String? error});

  /// Starts a live voice session with the AI. [agent] is what the AI agent needs, as with [sendMessage].
  void voiceStart({Map<String, dynamic>? agent});

  /// The customer's speech, in small pieces: 16-bit little-endian PCM at 16 kHz, mono.
  void voiceAudio(Uint8List pcm);
  void voiceStop();
  void sendTyping(int conversationId, bool typing);

  /// The customer accepts ([lang]) or declines (null) replies in their own language.
  Future<void> setReplyLang(int conversationId, String? lang);

  /// "Translate" on one reply into [to]. Null when it is already in that language or translation is unavailable.
  Future<String?> translateMessage(int conversationId, String messageId, String to);

  /// The visitor moved to another screen. [path] looks like a URL path, for example `/checkout`.
  void sendPage({required String path, String? title, String? previousPath, int? timeSpentMs});
  void sendPageExit({required String path, required int timeSpentMs});
  void disconnect();
  void dispose();
}

/// Talks to the `/chat` namespace over Socket.IO.
class SocketIoRealtime implements KerabieRealtime {
  io.Socket? _socket;
  final _controller = StreamController<KerabieEvent>.broadcast();

  @override
  Stream<KerabieEvent> get events => _controller.stream;

  @override
  bool get isConnected => _socket?.connected ?? false;

  @override
  void connect({
    required String baseUrl,
    required int orgId,
    required String sessionId,
    required String appName,
    required String appVersion,
    required String appBuild,
    KerabieUser? user,
  }) {
    _socket?.dispose();
    final socket = io.io(
      '$baseUrl/chat',
      io.OptionBuilder()
          .setTransports(['websocket'])
          .setAuth({'role': 'visitor'})
          .enableReconnection()
          .setReconnectionDelay(1000)
          .setReconnectionDelayMax(30000)
          .setRandomizationFactor(0.5)
          // The client caches sockets by host and port; a fresh one per connect keeps these options in effect.
          .enableForceNew()
          .disableAutoConnect()
          .build(),
    );
    _socket = socket;

    socket.onConnect((_) {
      socket.emit('visitor:init', {
        'orgId': orgId,
        'sessionId': sessionId,
        'name': user?.name,
        'email': user?.email,
        'customData': {
          'appName': appName,
          'appVersion': appVersion,
          'appBuild': appBuild,
          // Lets agents see ios or android next to the app version.
          if (defaultTargetPlatform == TargetPlatform.iOS) 'platform': 'ios',
          if (defaultTargetPlatform == TargetPlatform.android) 'platform': 'android',
          ...?user?.customAttributes,
        },
      });
      _controller.add(const KerabieEvent('connect'));
    });
    socket.onDisconnect((_) => _controller.add(const KerabieEvent('disconnect')));

    void forward(String serverEvent, String name) {
      socket.on(serverEvent, (data) {
        _controller.add(KerabieEvent(name, data is Map ? Map<String, dynamic>.from(data) : const {}));
      });
    }

    forward('visitor:ready', 'ready');
    forward('chat:message', 'message');
    forward('chat:typing', 'typing');
    forward('chat:read', 'read');
    forward('agents:online', 'agents');
    forward('chat:status_change', 'status');
    forward('chat:message:linkpreview', 'linkpreview');
    forward('chat:message:start', 'start');
    forward('chat:message:chunk', 'chunk');
    forward('chat:lang-suggest', 'lang_suggest');
    forward('chat:translation', 'translation');
    forward('call:incoming', 'call_incoming');
    forward('call:ringing', 'call_ringing');
    forward('call:queued', 'call_queued');
    forward('call:accepted', 'call_accepted');
    forward('call:ended', 'call_ended');
    forward('agent:request', 'agent_request');
    forward('voice:ready', 'voice_ready');
    forward('voice:state', 'voice_state');
    forward('voice:transcript', 'voice_transcript');
    forward('voice:interrupted', 'voice_interrupted');
    forward('voice:ended', 'voice_ended');
    forward('voice:error', 'voice_error');
    socket.on('voice:audio', (data) {
      final pcm = data is Uint8List ? data : (data is List ? Uint8List.fromList(data.cast<int>()) : null);
      if (pcm != null) _controller.add(KerabieEvent('voice_audio', {'pcm': pcm}));
    });

    socket.connect();
  }

  @override
  void sendMessage({int? conversationId, required String body, String? attachmentType, String? attachmentKey, String? attachmentName, KerabieChoice? choice, Map<String, dynamic>? agent}) {
    _socket?.emit('visitor:message', {
      'conversationId': conversationId,
      'body': body,
      if (choice != null) 'choice': {'flowId': choice.flowId, 'choiceId': choice.choiceId},
      if (attachmentType != null) 'type': attachmentType,
      if (attachmentType != null) 'metadata': {'key': attachmentKey, 'fileName': attachmentName},
      // An empty map (not nothing) tells the server nobody is signed in any more.
      if (agent != null) 'agent': agent,
    });
  }

  @override
  void answerAgent(String requestId, {String? result, String? error}) {
    _socket?.emit('agent:result', {'requestId': requestId, if (error != null) 'error': error else 'result': result});
  }

  @override
  void voiceStart({Map<String, dynamic>? agent}) => _socket?.emit('voice:start', {if (agent != null) 'agent': agent});

  @override
  void voiceAudio(Uint8List pcm) => _socket?.emit('voice:audio', pcm);

  @override
  void voiceStop() => _socket?.emit('voice:stop');

  @override
  void sendPage({required String path, String? title, String? previousPath, int? timeSpentMs}) {
    _socket?.emit('visitor:page', {
      'url': path,
      if (title != null) 'title': title,
      if (previousPath != null) 'previousUrl': previousPath,
      if (timeSpentMs != null) 'timeSpentMs': timeSpentMs,
    });
  }

  @override
  void sendPageExit({required String path, required int timeSpentMs}) {
    _socket?.emit('visitor:page_exit', {'url': path, 'timeSpentMs': timeSpentMs});
  }

  @override
  void sendTyping(int conversationId, bool typing) {
    _socket?.emit('chat:typing', {'conversationId': conversationId, 'typing': typing});
  }

  /// One request/response round trip: the server answers with a plain event, or an `exception`.
  Future<Map<String, dynamic>> _request(String event, Map<String, dynamic> payload, String replyEvent) {
    final socket = _socket;
    if (socket == null || !socket.connected) return Future.error(StateError('Not connected'));
    final done = Completer<Map<String, dynamic>>();
    late final Timer timer;
    late void Function(dynamic) onReply;
    late void Function(dynamic) onException;
    void cleanup() {
      timer.cancel();
      socket.off(replyEvent, onReply);
      socket.off('exception', onException);
    }

    onReply = (data) {
      cleanup();
      if (!done.isCompleted) done.complete(data is Map ? Map<String, dynamic>.from(data) : const {});
    };
    onException = (data) {
      cleanup();
      if (!done.isCompleted) done.completeError(StateError(data is Map ? '${data['message']}' : '$data'));
    };
    timer = Timer(const Duration(seconds: 15), () {
      cleanup();
      if (!done.isCompleted) done.completeError(TimeoutException('Timed out'));
    });
    socket.on(replyEvent, onReply);
    socket.on('exception', onException);
    socket.emit(event, payload);
    return done.future;
  }

  @override
  Future<void> setReplyLang(int conversationId, String? lang) async {
    await _request('visitor:set-reply-lang', {'conversationId': conversationId, 'lang': lang}, 'visitor:reply-lang-set');
  }

  @override
  Future<String?> translateMessage(int conversationId, String messageId, String to) async {
    final id = int.tryParse(messageId);
    if (id == null) return null;
    final res = await _request('visitor:translate', {'conversationId': conversationId, 'messageId': id, 'to': to}, 'visitor:translated');
    final out = res['translated'];
    return out is String ? out : null;
  }

  @override
  void disconnect() {
    _socket?.dispose();
    _socket = null;
  }

  @override
  void dispose() {
    disconnect();
    _controller.close();
  }
}
