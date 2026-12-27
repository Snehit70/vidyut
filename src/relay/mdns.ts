import type { EventEmitter } from "node:events";
import multicastDns from "multicast-dns";

export interface MdnsQuestion {
  name: string;
  type: string;
}

export interface MdnsResponder {
  on(event: "query", handler: (query: { questions: MdnsQuestion[] }) => void): void;
  respond(records: MdnsRecord[]): void;
  destroy(): void;
}

export type MdnsRecord =
  | { name: string; type: "PTR"; ttl: number; data: string }
  | { name: string; type: "SRV"; ttl: number; data: { priority: number; weight: number; port: number; target: string } }
  | { name: string; type: "TXT"; ttl: number; data: string[] }
  | { name: string; type: "A"; ttl: number; data: string };

interface MdnsAdvertisementOptions {
  responder?: MdnsResponder;
  instanceName: string;
  hostName: string;
  port: number;
  /** A function is asked for every answer, because a laptop changes networks. */
  addresses: string[] | (() => string[]);
  /** mDNS could not run. The phone can still pair by QR or typed address. */
  onError?: (error: Error) => void;
}

const serviceName = "_vidyut._tcp.local";

export function startMdnsAdvertisement(options: MdnsAdvertisementOptions): () => void {
  const announce = () => responder.respond(createServiceRecords(options));
  const responder = options.responder ?? createResponder(announce, options.onError);
  const answerableNames = new Set([
    ...createServiceRecords(options).map((record) => record.name),
    hostRecordName(options),
  ]);

  responder.on("query", (query) => {
    if (query.questions.some((question) => answerableNames.has(question.name))) announce();
  });
  announce();

  return () => {
    responder.destroy();
  };
}

function createResponder(onNewAddress: () => void, onError?: (error: Error) => void): MdnsResponder {
  const responder = multicastDns() as MdnsResponder & EventEmitter;
  // Without a listener, a port 5353 that is taken would throw and end the relay.
  responder.on("error", (error: Error) => onError?.(error));
  // Emitted when the library joins the group on an address it had not seen.
  responder.on("networkInterface", onNewAddress);
  return responder;
}

function hostRecordName(options: MdnsAdvertisementOptions): string {
  return `${options.hostName}.local`;
}

function createServiceRecords(options: MdnsAdvertisementOptions): MdnsRecord[] {
  const instanceServiceName = `${options.instanceName}.${serviceName}`;
  const target = hostRecordName(options);
  const addresses = typeof options.addresses === "function" ? options.addresses() : options.addresses;
  return [
    { name: serviceName, type: "PTR", ttl: 120, data: instanceServiceName },
    {
      name: instanceServiceName,
      type: "SRV",
      ttl: 120,
      data: { priority: 0, weight: 0, port: options.port, target },
    },
    {
      name: instanceServiceName,
      type: "TXT",
      ttl: 120,
      data: ["v=1", "service=vidyut"],
    },
    ...addresses.map((address): MdnsRecord => ({ name: target, type: "A", ttl: 120, data: address })),
  ];
}
