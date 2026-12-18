import 'package:connect/core/error/failures.dart';
import 'package:connect/core/sync/outbox_handler.dart';
import 'package:connect/features/chat/data/sync/chat_send_handler.dart';
import 'package:connect/features/chat/domain/repositories/chat_repository.dart';
import 'package:dartz/dartz.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockChatRepository extends Mock implements ChatRepository {}

void main() {
  late _MockChatRepository repository;
  late ChatSendHandler handler;
  const payload = {
    ChatSendHandler.kRoom: 'global',
    ChatSendHandler.kContent: 'hi',
  };

  setUp(() {
    repository = _MockChatRepository();
    handler = ChatSendHandler(repository);
  });

  void answer(Either<Failure, Unit> result) => when(
        () => repository.sendMessage(
          room: any(named: 'room'),
          content: any(named: 'content'),
          replyToId: any(named: 'replyToId'),
        ),
      ).thenAnswer((_) async => result);

  test('keeps the message queued while the encryption key is missing',
      () async {
    answer(const Left(EncryptionFailure()));
    expect(await handler.handle(payload), SyncOutcome.retry);
  });

  test('drops a message the server rejected', () async {
    answer(const Left(ServerFailure()));
    expect(await handler.handle(payload), SyncOutcome.fail);
  });

  test('reports a sent message', () async {
    answer(const Right(unit));
    expect(await handler.handle(payload), SyncOutcome.success);
  });
}
