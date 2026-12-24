import React, { useEffect, useRef, useState } from "react";
import { Alert, Image, Linking, PermissionsAndroid, Platform, Pressable, ScrollView, type ScrollViewInstance, StyleSheet, Text, View } from "react-native";
import { SafeAreaProvider, SafeAreaView } from "react-native-safe-area-context";
import { StatusBar } from "expo-status-bar";
import { Manrope_500Medium, Manrope_700Bold, useFonts } from "@expo-google-fonts/manrope";
import { ArrowDown, ArrowUp, BellRing, ChevronDown, ChevronUp, Files, Laptop, Plus, Send as Plane, Smartphone, TriangleAlert, WifiOff, X } from "lucide-react-native";
import Send, { type Device, type State, type Transfer } from "./modules/send";

const coral = "#ff6b4f", ink = "#10131f", dim = "#a3a9bd", white = "#f7f4ee", edge = "#2b3148";

const size = (bytes: number) => {
  const units = ["bytes", "KB", "MB", "GB", "TB"];
  const i = bytes < 1000 ? 0 : Math.min(4, Math.floor(Math.log10(bytes) / 3));
  const value = bytes / 1000 ** i;
  return `${i > 1 && value < 100 ? value.toFixed(1) : Math.round(value)} ${units[i]}`;
};
const time = (ms: number) => {
  const date = new Date(ms);
  return date.toDateString() === new Date().toDateString()
    ? date.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" })
    : date.toLocaleDateString([], { month: "short", day: "numeric" });
};

function Button({ label, quiet, onPress }: { label: string; quiet?: boolean; onPress: () => void }) {
  return (
    <Pressable accessibilityRole="button" onPress={onPress} style={({ pressed }) => [s.button, quiet && s.quiet, pressed && s.pressed]}>
      <Text style={[s.buttonText, quiet && { color: white }]}>{label}</Text>
    </Pressable>
  );
}

function IconButton({ label, onPress }: { label: string; onPress: () => void }) {
  return (
    <Pressable accessibilityRole="button" accessibilityLabel={label} hitSlop={12} onPress={onPress}>
      <X color={dim} size={22} />
    </Pressable>
  );
}

function Notice({ icon, title, children }: { icon: React.ReactNode; title: string; children: React.ReactNode }) {
  return (
    <View style={[s.card, s.pad]}>
      <View style={s.head}>
        {icon}
        <Text style={[s.title, s.grow]}>{title}</Text>
      </View>
      {children}
    </View>
  );
}

function DeviceRow({ device, staged, first }: { device: Device; staged: boolean; first: boolean }) {
  const Icon = device.kind === "mac" ? Laptop : Smartphone;
  const ready = device.online && !device.asking;
  const forget = () =>
    Alert.alert(`Forget ${device.name}?`, "It can't send files to this phone until you allow it again.", [
      { text: "Cancel", style: "cancel" },
      { text: "Forget", style: "destructive", onPress: () => Send.forget(device.address) },
    ]);
  return (
    <Pressable
      accessibilityRole="button"
      accessibilityLabel={staged ? `Send to ${device.name}` : `Choose files for ${device.name}`}
      accessibilityState={{ disabled: !ready }}
      onPress={() => ready && (staged ? Send.send(device.address) : Send.pick(device.address))}
      onLongPress={forget}
      android_ripple={ready ? { color: "#ffffff18" } : undefined}
      style={[s.row, !first && s.line]}
    >
      <Icon color={ready ? coral : dim} size={24} />
      <View style={s.grow}>
        <Text style={s.title} numberOfLines={1}>{device.name}</Text>
        <Text style={s.dim}>{!device.online ? "Offline" : device.asking ? "Open MySend there and tap Allow" : "Online"}</Text>
      </View>
      {ready && (staged ? <Plane color={coral} size={22} /> : <Plus color={dim} size={22} />)}
    </Pressable>
  );
}

function TransferRow({ transfer, first }: { transfer: Transfer; first: boolean }) {
  const running = transfer.state === "active" || transfer.state === "waiting";
  const Icon = transfer.state === "failed" ? TriangleAlert : transfer.incoming ? ArrowDown : ArrowUp;
  const other = `${transfer.incoming ? "From" : "To"} ${transfer.device}`;
  const detail = {
    active: `${other} · ${size(transfer.sent)} of ${size(transfer.bytes)}`,
    waiting: `${other} · Reconnecting…`,
    done: `${other} · ${size(transfer.bytes)} · ${time(transfer.time)}`,
    cancelled: `${other} · Cancelled`,
    failed: transfer.error ?? "Something went wrong",
  }[transfer.state];
  const [names, setNames] = useState<(string | null)[]>();
  const open = async (index: number | null) => {
    if (!(await Send.open(transfer.id, index))) Alert.alert("Can't open this file", "It's in the MySend folder in Downloads, unless you moved or deleted it.");
  };
  const can = transfer.files.length > 0;
  const several = transfer.files.length > 1;
  const Chevron = names ? ChevronUp : ChevronDown;
  const press = async () => {
    if (!several) return open(0);
    setNames(names ? undefined : await Send.names(transfer.id));
  };
  const row = (
    <Pressable disabled={!can} onPress={press} accessibilityRole={can ? "button" : undefined}
      accessibilityHint={can ? (several ? "Shows its files" : "Opens it") : undefined} accessibilityState={several ? { expanded: !!names } : undefined}
      android_ripple={{ color: "#ffffff18" }} style={[s.row, !first && s.line]}>
      <Icon color={running || transfer.state === "done" ? coral : dim} size={22} />
      <View style={s.grow}>
        <Text style={s.title} numberOfLines={1} ellipsizeMode="middle">{transfer.title}</Text>
        {running && (
          <View style={s.track} accessibilityRole="progressbar" accessibilityValue={{ min: 0, max: 100, now: Math.round((100 * transfer.sent) / Math.max(1, transfer.bytes)) }}>
            <View style={[s.fill, { width: `${(100 * transfer.sent) / Math.max(1, transfer.bytes)}%` }]} />
          </View>
        )}
        <Text style={s.dim}>{detail}</Text>
      </View>
      {running && <IconButton label={`Cancel ${transfer.title}`} onPress={() => Send.cancel(transfer.id)} />}
      {can && (several ? <Chevron color={dim} size={22} /> : <Text style={s.clear}>Open</Text>)}
    </Pressable>
  );
  if (!names) return row;
  return (
    <View>
      {row}
      {names.map((name, i) => (
        <Pressable key={transfer.files[i]} disabled={!name} onPress={() => open(i)} accessibilityRole="button" accessibilityState={{ disabled: !name }}
          android_ripple={{ color: "#ffffff18" }} style={s.file}>
          <Text style={[s.text, s.grow, !name && { color: dim }]} numberOfLines={1} ellipsizeMode="middle">{name ?? "Deleted"}</Text>
          {name && <Text style={s.clear}>Open</Text>}
        </Pressable>
      ))}
      <Pressable onPress={() => open(null)} accessibilityRole="button" android_ripple={{ color: "#ffffff18" }} style={s.file}>
        <Text style={[s.dim, s.grow]}>Show all in Downloads</Text>
      </Pressable>
    </View>
  );
}

const allowNotifications = async () => {
  if (Number(Platform.Version) < 33) return Linking.openSettings();
  // Android stops asking after a permission is refused twice.
  if ((await PermissionsAndroid.request("android.permission.POST_NOTIFICATIONS")) === "never_ask_again") Linking.openSettings();
  Send.refresh();
};

function Main() {
  const [state, setState] = useState<State>();
  useEffect(() => {
    Send.state().then((json) => setState(JSON.parse(json)));
    const changes = Send.addListener("change", (event) => setState(JSON.parse(event.state)));
    return () => changes.remove();
  }, []);
  // Files shared from another app, and new devices, appear at the top.
  const page = useRef<ScrollViewInstance>(null);
  const top = `${state?.preparing} ${state?.staged?.title} ${state?.problem} ${state?.requests.length}`;
  useEffect(() => page.current?.scrollTo({ y: 0 }), [top]);
  if (!state) return null;
  const { devices, requests, staged, transfers } = state;

  return (
    <ScrollView ref={page} contentContainerStyle={s.body}>
      <View style={s.header}>
        <Image source={require("./mark.png")} style={s.mark} />
        <View style={s.grow}>
          <Text style={s.brand}>MySend</Text>
          <Text style={s.dim} accessibilityLiveRegion="polite">
            {!state.tailscale ? "Tailscale is off" : devices.length ? "Ready to receive" : "No devices yet"}
          </Text>
        </View>
      </View>

      {!state.tailscale && (
        <Notice icon={<WifiOff color={coral} size={22} />} title="Connect Tailscale">
          <Text style={s.dim}>MySend only sends and receives over Tailscale. It reconnects on its own.</Text>
        </Notice>
      )}

      {requests.map((request) => (
        <Notice key={request.address} icon={request.kind === "mac" ? <Laptop color={coral} size={24} /> : <Smartphone color={coral} size={24} />} title={`Allow ${request.name}?`}>
          <Text style={s.dim}>
            {request.kind === "mac" ? "It and the other devices on its Tailscale account" : "It"} can then send files to this phone. Its Tailscale address is {request.address}.
          </Text>
          <View style={s.pair}>
            <View style={s.grow}><Button quiet label="Not now" onPress={() => Send.ignore(request.address)} /></View>
            <View style={s.grow}><Button label="Allow" onPress={() => Send.allow(request.address)} /></View>
          </View>
        </Notice>
      ))}

      {state.problem && (
        <View style={[s.card, s.row]}>
          <TriangleAlert color={coral} size={22} />
          <Text style={[s.text, s.grow]}>{state.problem}</Text>
          <IconButton label="Dismiss" onPress={() => Send.unstage()} />
        </View>
      )}
      {(staged || state.preparing) && (
        <View style={[s.card, s.row, s.staged]}>
          <Files color={coral} size={24} />
          <View style={s.grow}>
            <Text style={s.title} numberOfLines={1} ellipsizeMode="middle">{staged ? `Send ${staged.title}` : "Getting files ready…"}</Text>
            {staged && <Text style={s.dim}>{size(staged.bytes)} · {devices.length ? "Choose a device" : "Add a device first"}</Text>}
          </View>
          {staged && <IconButton label="Don't send" onPress={() => Send.unstage()} />}
        </View>
      )}

      {devices.length > 0 ? (
        <>
          <View style={s.card}>
            {devices.map((device, i) => <DeviceRow key={device.address} device={device} staged={!!staged} first={i === 0} />)}
          </View>
          {!staged && <Text style={[s.dim, s.hint]}>Tap a device to choose files, or share files to MySend from another app.</Text>}
        </>
      ) : (
        state.tailscale && requests.length === 0 && (
          <View style={[s.card, s.pad]}>
            <Text style={s.title}>Looking for your Mac…</Text>
            <Text style={s.dim}>Open MySend on a Mac that uses the same Tailscale account. It appears here within half a minute.</Text>
          </View>
        )
      )}

      {devices.length > 0 && (!state.battery || !state.notifications || !state.readyHidden) && (
        <Notice icon={<BellRing color={coral} size={22} />} title="Finish setting up">
          {!state.battery && (
            <>
              <Text style={s.dim}>Let MySend run in the background, so files arrive while your phone is locked.</Text>
              <Button quiet label="Allow in background" onPress={() => Send.allowBackground()} />
            </>
          )}
          {!state.notifications && (
            <>
              <Text style={s.dim}>Get a notification when files arrive.</Text>
              <Button quiet label="Allow notifications" onPress={allowNotifications} />
            </>
          )}
          {state.notifications && !state.readyHidden && (
            <>
              <Text style={s.dim}>Hide the “Ready to receive files” notification by turning it off in Android's settings. Files still arrive.</Text>
              <Button quiet label="Hide notification" onPress={() => Send.hideReady()} />
            </>
          )}
        </Notice>
      )}

      {transfers.length > 0 && (
        <>
          <View style={[s.head, s.section]}>
            <Text style={[s.title, s.grow]}>Recent</Text>
            <Pressable accessibilityRole="button" hitSlop={12} onPress={() => Send.clear()}><Text style={s.clear}>Clear</Text></Pressable>
          </View>
          <View style={s.card}>
            {transfers.map((transfer, i) => <TransferRow key={transfer.id} transfer={transfer} first={i === 0} />)}
          </View>
        </>
      )}
    </ScrollView>
  );
}

export default function App() {
  const [ready] = useFonts({ Manrope_500Medium, Manrope_700Bold });
  return (
    <SafeAreaProvider>
      <SafeAreaView style={s.screen}>
        <StatusBar style="light" />
        {ready && <Main />}
      </SafeAreaView>
    </SafeAreaProvider>
  );
}

const s = StyleSheet.create({
  screen: { flex: 1, backgroundColor: ink },
  body: { padding: 20, gap: 14 },
  header: { flexDirection: "row", alignItems: "center", gap: 12, paddingVertical: 8 },
  mark: { width: 44, height: 44 },
  brand: { color: white, fontFamily: "Manrope_700Bold", fontSize: 26 },
  text: { color: white, fontFamily: "Manrope_500Medium", fontSize: 15, lineHeight: 21 },
  title: { color: white, fontFamily: "Manrope_700Bold", fontSize: 17 },
  dim: { color: dim, fontFamily: "Manrope_500Medium", fontSize: 14, lineHeight: 20 },
  hint: { paddingHorizontal: 6 },
  clear: { color: coral, fontFamily: "Manrope_700Bold", fontSize: 14 },
  card: { backgroundColor: "#191d2d", borderColor: edge, borderWidth: 1, borderRadius: 24, overflow: "hidden" },
  staged: { borderColor: coral },
  pad: { padding: 18, gap: 12 },
  head: { flexDirection: "row", alignItems: "center", gap: 12 },
  section: { paddingHorizontal: 6, paddingTop: 8 },
  pair: { flexDirection: "row", gap: 10 },
  row: { flexDirection: "row", alignItems: "center", gap: 14, paddingHorizontal: 18, paddingVertical: 14, minHeight: 72 },
  file: { flexDirection: "row", alignItems: "center", gap: 14, paddingLeft: 54, paddingRight: 18, minHeight: 48 },
  line: { borderTopWidth: 1, borderColor: edge },
  grow: { flex: 1 },
  button: { alignItems: "center", justifyContent: "center", minHeight: 50, borderRadius: 16, backgroundColor: coral, paddingHorizontal: 18 },
  buttonText: { color: ink, fontFamily: "Manrope_700Bold", fontSize: 16 },
  quiet: { backgroundColor: "#2a3047" },
  pressed: { opacity: 0.75 },
  track: { height: 6, borderRadius: 3, backgroundColor: edge, marginVertical: 7, overflow: "hidden" },
  fill: { height: 6, borderRadius: 3, backgroundColor: coral },
});
