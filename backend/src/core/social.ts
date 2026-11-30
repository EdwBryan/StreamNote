import { createHash } from 'node:crypto';
import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DeleteCommand, DynamoDBDocumentClient, PutCommand, QueryCommand } from '@aws-sdk/lib-dynamodb';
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
};

export interface PushSubscription { endpoint: string; keys: { p256dh: string; auth: string } }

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
}
