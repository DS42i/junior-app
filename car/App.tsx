import { useEffect, useState } from 'react';
import { ScrollView, StyleSheet, Text, TextInput, TouchableOpacity, View } from 'react-native';
import { StatusBar } from 'expo-status-bar';
import { requireOptionalNativeModule } from 'expo';

type Dev = { id: string; name: string; rssi: number; likely: boolean };
const Car: any = requireOptionalNativeModule('JuniorCar');

const PHASE_HE: Record<string, string> = {
  off: 'לא מוגדר',
  parked: 'ממתין למתאם',
  connecting: 'מתחבר',
  initializing: 'מאתחל מתאם',
  armed: 'מחובר, בודק אם המנוע פועל',
  trip: 'בנסיעה, מנטר',
  idle: 'מחובר, מנוע כבוי',
};

export default function App() {
  const [st, setSt] = useState<any>({});
  const [devs, setDevs] = useState<Dev[]>([]);
  const [log, setLog] = useState<string[]>([]);
  const [code, setCode] = useState('');
  const [msg, setMsg] = useState('');

  useEffect(() => {
    if (!Car) return;
    const refresh = () => { try { setSt(Car.status()); } catch {} };
    refresh();
    setLog(Car.log().slice(-60));
    const s1 = Car.addListener('onStatus', refresh);
    const s2 = Car.addListener('onDevice', (d: Dev) =>
      setDevs((prev) => [...prev.filter((x) => x.id !== d.id), d].sort((a, b) => Number(b.likely) - Number(a.likely) || b.rssi - a.rssi)));
    const s3 = Car.addListener('onLog', (e: { line: string }) => setLog((l) => [...l.slice(-59), e.line]));
    const t = setInterval(refresh, 3000);
    return () => { s1.remove(); s2.remove(); s3.remove(); clearInterval(t); };
  }, []);

  if (!Car) return <View style={s.c}><Text style={s.h}>מודול הרכב לא נטען</Text></View>;

  const pair = async () => {
    setMsg('מצמד…');
    const r = await Car.pair(code.trim());
    setMsg(r.ok ? 'צומד לג׳וניור ✅' : `לא הצליח: ${r.error}`);
    setSt(Car.status());
  };
  const testOn = !!st?.cfg?.testRpm;
  const fmt = (v: number, u: string) => (typeof v === 'number' && v > -100 && v >= 0 ? `${Math.round(v * 10) / 10}${u}` : '—');

  return (
    <ScrollView style={s.c} contentContainerStyle={{ paddingBottom: 60 }}>
      <StatusBar style="light" />
      <Text style={s.h}>ג׳וניור רכב</Text>

      <View style={s.card}>
        <Text style={s.big}>{PHASE_HE[st.phase] ?? st.phase ?? '…'}</Text>
        <Text style={s.t}>סל״ד {fmt(st.rpm, '')} · חום {fmt(st.coolant, '°')} · מתח {fmt(st.volt, 'V')} · מהירות {fmt(st.speed, '')}</Text>
        <Text style={s.small}>נסיעות: {st.tripsDone ?? 0} · ממתינים לשליחה: {st.outbox ?? 0} · {st.paired ? 'מחובר לג׳וניור' : 'לא צומד'}</Text>
      </View>

      {!st.paired && (
        <View style={s.card}>
          <Text style={s.t}>1. בטלגרם לג׳וניור תכתוב: קוד לרכב. תקליד כאן את 6 הספרות:</Text>
          <TextInput style={s.in} value={code} onChangeText={setCode} keyboardType="number-pad" maxLength={6} placeholder="123456" placeholderTextColor="#667" />
          <Btn label="צמד" onPress={pair} />
          {!!msg && <Text style={s.t}>{msg}</Text>}
        </View>
      )}

      <View style={s.card}>
        <Text style={s.t}>{st.device ? 'מתאם נבחר ✅' : '2. ליד הרכב (מנוע פועל): חפש מתאם ובחר את KONNWEI'}</Text>
        <Btn label="חפש מתאם" onPress={() => { setDevs([]); Car.startScan(); }} />
        {devs.map((d) => (
          <TouchableOpacity key={d.id} style={[s.dev, d.likely && s.likely]} onPress={() => { Car.choose(d.id); setDevs([]); }}>
            <Text style={s.t}>{d.name || 'ללא שם'} {d.likely ? '⭐' : ''}  ({d.rssi})</Text>
          </TouchableOpacity>
        ))}
        {!!st.device && <Btn label="התחבר עכשיו" onPress={() => Car.arm()} />}
      </View>

      <View style={s.card}>
        <Text style={s.t}>בדיקות</Text>
        <Btn label="השמע התראת בדיקה" onPress={() => Car.testAlert('test')} />
        <Btn label={testOn ? 'מצב בדיקה: פעיל (סל״ד מעל 2,500 = התראה)' : 'הפעל מצב בדיקה (סל״ד מעל 2,500)'}
          onPress={() => Car.setConfig(JSON.stringify({ testRpm: !testOn }))} />
        <Text style={s.small}>אל תסגור את האפליקציה בהחלקה. היא עובדת ברקע לבד.</Text>
      </View>

      <View style={s.card}>
        <Text style={s.t}>יומן</Text>
        {log.slice(-25).reverse().map((l, i) => <Text key={i} style={s.log}>{l}</Text>)}
      </View>
    </ScrollView>
  );
}

function Btn({ label, onPress }: { label: string; onPress: () => void }) {
  return <TouchableOpacity style={s.btn} onPress={onPress}><Text style={s.btnT}>{label}</Text></TouchableOpacity>;
}

const s = StyleSheet.create({
  c: { flex: 1, backgroundColor: '#0d1117', paddingTop: 60, paddingHorizontal: 16 },
  h: { color: '#fff', fontSize: 28, fontWeight: '700', textAlign: 'right', marginBottom: 12 },
  card: { backgroundColor: '#161b22', borderRadius: 14, padding: 14, marginBottom: 12 },
  big: { color: '#7ee787', fontSize: 22, fontWeight: '700', textAlign: 'right', marginBottom: 6 },
  t: { color: '#e6edf3', fontSize: 15, textAlign: 'right', marginBottom: 6 },
  small: { color: '#8b949e', fontSize: 12, textAlign: 'right' },
  in: { backgroundColor: '#0d1117', color: '#fff', fontSize: 22, borderRadius: 10, padding: 10, textAlign: 'center', marginBottom: 8, letterSpacing: 6 },
  btn: { backgroundColor: '#238636', borderRadius: 10, padding: 12, marginTop: 6 },
  btnT: { color: '#fff', fontSize: 16, textAlign: 'center', fontWeight: '600' },
  dev: { padding: 10, borderRadius: 8, backgroundColor: '#0d1117', marginTop: 6 },
  likely: { borderWidth: 1, borderColor: '#7ee787' },
  log: { color: '#8b949e', fontSize: 11, textAlign: 'left', fontFamily: 'Menlo' },
});
