import { requireNativeModule, type NativeModule } from "expo";

export type Device = { address: string; name: string; kind: "mac" | "android"; online: boolean; /** It still has to allow this phone. */ asking: boolean };

export type Transfer = {
  id: string;
  incoming: boolean;
  device: string;
  title: string;
  bytes: number;
  sent: number;
  state: "active" | "waiting" | "done" | "failed" | "cancelled";
  error?: string;
  /** Received files. Empty for sent ones. */
  files: string[];
  /** When it started. */
  time: number;
};

export type State = {
  /** Whether Tailscale is connected. */
  tailscale: boolean;
  devices: Device[];
  /** Devices that wait to be allowed. */
  requests: Pick<Device, "address" | "name" | "kind">[];
  /** Files that wait for a device to be chosen. */
  staged?: { title: string; bytes: number };
  /** Whether files are being opened. This takes a while if they have to be downloaded. */
  preparing: boolean;
  problem?: string;
  transfers: Transfer[];
  notifications: boolean;
  /** Whether the "Ready to receive files" notification is turned off. */
  readyHidden: boolean;
  /** Whether Android lets MySend run while the phone sleeps. */
  battery: boolean;
};

declare class SendModule extends NativeModule<{ change(event: { state: string }): void }> {
  state(): Promise<string>;
  refresh(): Promise<void>;
  allow(address: string): Promise<void>;
  ignore(address: string): Promise<void>;
  forget(address: string): Promise<void>;
  /** Chooses files, then sends them. */
  pick(address: string): Promise<void>;
  /** Sends the staged files. */
  send(address: string): Promise<void>;
  unstage(): Promise<void>;
  cancel(id: string): Promise<void>;
  /** Opens one received file, or Downloads if there is no index and there were several. False if no app can open it. */
  open(id: string, index: number | null): Promise<boolean>;
  /** Names of the received files, in the order of `files`. Null for ones that were deleted. */
  names(id: string): Promise<(string | null)[]>;
  clear(): Promise<void>;
  allowBackground(): Promise<void>;
  /** Opens the setting that turns off the "Ready to receive files" notification. */
  hideReady(): Promise<void>;
}

export default requireNativeModule<SendModule>("Send");
