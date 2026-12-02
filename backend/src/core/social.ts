import { createHash } from 'node:crypto';
import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { BatchWriteCommand, DeleteCommand, DynamoDBDocumentClient, GetCommand, PutCommand, QueryCommand, UpdateCommand } from '@aws-sdk/lib-dynamodb';
import type { Config } from '../config.js';

function clientOptions(cfg: Config) {
  return {
    region: cfg.aws.region,
    endpoint: cfg.aws.endpoint,
    ...(cfg.aws.endpoint
      ? { credentials: { accessKeyId: process.env.AWS_ACCESS_KEY_ID ?? 'test', secretAccessKey: process.env.AWS_SECRET_ACCESS_KEY ?? 'test' } }
      : {}),
  };
}

/** Llaves de la tabla social; funciones puras para poder probarlas */
export const keys = {
  user: (userId: string) => `user#${userId}`,
  push: (endpoint: string) => `push#${createHash('sha256').update(endpoint).digest('hex').slice(0, 32)}`,
  connection: (connectionId: string) => `conn#${connectionId}`,
  channel: (channel: string) => `channel#${channel}`,
  note: (noteId: string) => `note#${noteId}`,
  comment: (createdAt: string, id: string) => `comment#${createdAt}#${id}`,
  reaction: (type: ReactionType, userId: string) => `reaction#${type}#${userId}`,
};

export interface PushSubscription { endpoint: string; keys: { p256dh: string; auth: string } }
export interface ConnectionUser { id: string; name: string }
export interface ChannelConnection { connectionId: string; userId: string; userName: string }
export interface ConnectionMeta { userId: string; userName: string; channels: string[] }
export interface Comment { id: string; noteId: string; authorId: string; authorName: string; text: string; createdAt: string }
export const reactionTypes = ['like', 'love', 'idea', 'question', 'party'] as const;
export type ReactionType = (typeof reactionTypes)[number];
export const isReactionType = (value: string): value is ReactionType => (reactionTypes as readonly string[]).includes(value);

const connectionExpiry = () => Math.floor(Date.now() / 1000) + 3 * 3600;

export class SocialStore {
  private doc: DynamoDBDocumentClient;

  constructor(private cfg: Config) {
    this.doc = DynamoDBDocumentClient.from(new DynamoDBClient(clientOptions(cfg)), { marshallOptions: { removeUndefinedValues: true } });
  }

  async savePush(userId: string, sub: PushSubscription) {
    await this.doc.send(
      new PutCommand({
        TableName: this.cfg.resources.socialTable,
        Item: { pk: keys.user(userId), sk: keys.push(sub.endpoint), sub },
      }),
    );
  }

  async pushSubs(userId: string): Promise<Array<{ sub: PushSubscription }>> {
    const result = await this.doc.send(
      new QueryCommand({
        TableName: this.cfg.resources.socialTable,
        KeyConditionExpression: 'pk = :pk AND begins_with(sk, :push)',
        ExpressionAttributeValues: { ':pk': keys.user(userId), ':push': 'push#' },
      }),
    );
    return (result.Items ?? []) as Array<{ sub: PushSubscription }>;
  }

  async deletePush(userId: string, endpoint: string) {
    await this.doc.send(
      new DeleteCommand({
        TableName: this.cfg.resources.socialTable,
        Key: { pk: keys.user(userId), sk: keys.push(endpoint) },
      }),
    );
  }

  async addComment(noteId: string, comment: Comment) {
    await this.doc.send(new PutCommand({
      TableName: this.cfg.resources.socialTable,
      Item: { pk: keys.note(noteId), sk: keys.comment(comment.createdAt, comment.id), ...comment },
    }));
  }

  async comments(noteId: string): Promise<Comment[]> {
    const result = await this.doc.send(new QueryCommand({
      TableName: this.cfg.resources.socialTable,
      KeyConditionExpression: 'pk = :pk AND begins_with(sk, :comment)',
      ExpressionAttributeValues: { ':pk': keys.note(noteId), ':comment': 'comment#' },
    }));
    return (result.Items ?? []) as Comment[];
  }

  async deleteComment(noteId: string, commentId: string) {
    const comment = (await this.comments(noteId)).find((item) => item.id === commentId);
    if (!comment) return false;
    await this.doc.send(new DeleteCommand({
      TableName: this.cfg.resources.socialTable,
      Key: { pk: keys.note(noteId), sk: keys.comment(comment.createdAt, comment.id) },
    }));
    return true;
  }

  async toggleReaction(noteId: string, type: ReactionType, userId: string) {
    const key = { pk: keys.note(noteId), sk: keys.reaction(type, userId) };
    const existing = await this.doc.send(new GetCommand({ TableName: this.cfg.resources.socialTable, Key: key }));
    if (existing.Item) { await this.doc.send(new DeleteCommand({ TableName: this.cfg.resources.socialTable, Key: key })); return false; }
    await this.doc.send(new PutCommand({ TableName: this.cfg.resources.socialTable, Item: { ...key, type, userId } }));
    return true;
  }

  async reactions(noteId: string, userId: string) {
    const result = await this.doc.send(new QueryCommand({ TableName: this.cfg.resources.socialTable, KeyConditionExpression: 'pk = :pk AND begins_with(sk, :reaction)', ExpressionAttributeValues: { ':pk': keys.note(noteId), ':reaction': 'reaction#' } }));
    const counts: Record<ReactionType, number> = { like: 0, love: 0, idea: 0, question: 0, party: 0 }; const mine: ReactionType[] = [];
    for (const item of result.Items ?? []) { const type = item.type as ReactionType; if (type in counts) { counts[type]++; if (item.userId === userId) mine.push(type); } }
    return { counts, mine };
  }

  async saveConnection(connectionId: string, user: ConnectionUser) {
    await this.doc.send(
      new PutCommand({
        TableName: this.cfg.resources.socialTable,
        Item: { pk: keys.connection(connectionId), sk: 'meta', userId: user.id, userName: user.name, expiresAt: connectionExpiry() },
      }),
    );
  }

  async listen(connectionId: string, channel: string, user: ConnectionUser) {
    const expiresAt = connectionExpiry();
    await this.doc.send(
      new PutCommand({
        TableName: this.cfg.resources.socialTable,
        Item: { pk: keys.channel(channel), sk: `conn#${connectionId}`, connectionId, userId: user.id, userName: user.name, expiresAt },
      }),
    );
    await this.doc.send(
      new UpdateCommand({
        TableName: this.cfg.resources.socialTable,
        Key: { pk: keys.connection(connectionId), sk: 'meta' },
        UpdateExpression: 'ADD channels :channel SET expiresAt = :expiresAt',
        ExpressionAttributeValues: { ':channel': new Set([channel]), ':expiresAt': expiresAt },
      }),
    );
  }

  async unlisten(connectionId: string, channel: string) {
    await this.doc.send(
      new DeleteCommand({ TableName: this.cfg.resources.socialTable, Key: { pk: keys.channel(channel), sk: `conn#${connectionId}` } }),
    );
    await this.doc.send(
      new UpdateCommand({
        TableName: this.cfg.resources.socialTable,
        Key: { pk: keys.connection(connectionId), sk: 'meta' },
        UpdateExpression: 'DELETE channels :channel',
        ExpressionAttributeValues: { ':channel': new Set([channel]) },
      }),
    );
  }

  async connections(channel: string): Promise<ChannelConnection[]> {
    const result = await this.doc.send(
      new QueryCommand({
        TableName: this.cfg.resources.socialTable,
        KeyConditionExpression: 'pk = :pk AND begins_with(sk, :conn)',
        ExpressionAttributeValues: { ':pk': keys.channel(channel), ':conn': 'conn#' },
      }),
    );
    return (result.Items ?? []) as ChannelConnection[];
  }

  async connection(connectionId: string): Promise<ConnectionMeta | null> {
    const result = await this.doc.send(
      new GetCommand({ TableName: this.cfg.resources.socialTable, Key: { pk: keys.connection(connectionId), sk: 'meta' } }),
    );
    if (!result.Item) return null;
    const channels = Array.from((result.Item.channels as Set<string> | string[] | undefined) ?? []);
    return { userId: String(result.Item.userId), userName: String(result.Item.userName), channels };
  }

  /** Borra la conexión y devuelve los canales que debe actualizar quien llama. */
  async dropConnection(connectionId: string): Promise<string[]> {
    const key = { pk: keys.connection(connectionId), sk: 'meta' };
    const result = await this.doc.send(new GetCommand({ TableName: this.cfg.resources.socialTable, Key: key }));
    const channels = Array.from((result.Item?.channels as Set<string> | string[] | undefined) ?? []);
    const deletes = [
      ...channels.map((channel) => ({ DeleteRequest: { Key: { pk: keys.channel(channel), sk: `conn#${connectionId}` } } })),
      { DeleteRequest: { Key: key } },
    ];
    for (let i = 0; i < deletes.length; i += 25) {
      await this.doc.send(new BatchWriteCommand({ RequestItems: { [this.cfg.resources.socialTable]: deletes.slice(i, i + 25) } }));
    }
    return channels;
  }
}
