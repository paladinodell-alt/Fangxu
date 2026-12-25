import Foundation

// New navigation labels extend the existing Labels.json fallback without replacing
// or reformatting the legacy localization resource (which remains authoritative).
enum SettingsNavigationLabels {
  private static let languages = ["de","en","es-419","fr","he","ja","ko","pt-BR","ru","zh-Hant"]
  private static let rows: [String:[String]] = [
    "通用与交互":["Allgemein & Bedienung","General & interaction","General e interacción","Général et interaction","כללי ואינטראקציה","一般と操作","일반 및 상호작용","Geral e interação","Основное и управление","通用與互動"],
    "刘海与显示":["Notch & Anzeige","Notch & display","Notch y pantalla","Encoche et affichage","מגרעת ותצוגה","ノッチと表示","노치 및 디스플레이","Notch e tela","Вырез и экран","瀏海與顯示"],
    "智能体与账号":["Agenten & Konten","Agents & accounts","Agentes y cuentas","Agents et comptes","סוכנים וחשבונות","エージェントとアカウント","에이전트 및 계정","Agentes e contas","Агенты и аккаунты","智慧體與帳號"],
    "用量与额度":["Nutzung & Limits","Usage & limits","Uso y límites","Utilisation et limites","שימוש ומכסות","使用量と上限","사용량 및 한도","Uso e limites","Использование и лимиты","用量與額度"],
    "提醒中心":["Hinweise","Alert center","Centro de alertas","Centre d’alertes","מרכז התראות","通知センター","알림 센터","Central de alertas","Центр уведомлений","提醒中心"],
    "声音与反馈":["Töne & Feedback","Sound & feedback","Sonido y respuesta","Sons et retour","צלילים ומשוב","サウンドとフィードバック","소리 및 피드백","Som e feedback","Звук и отклик","聲音與回饋"],
    "高级与隐私":["Erweitert & Datenschutz","Advanced & privacy","Avanzado y privacidad","Avancé et confidentialité","מתקדם ופרטיות","詳細とプライバシー","고급 및 개인정보","Avançado e privacidade","Расширенные и приватность","進階與隱私"],
    "关于与诊断":["Info & Diagnose","About & diagnostics","Acerca de y diagnóstico","À propos et diagnostic","אודות ואבחון","情報と診断","정보 및 진단","Sobre e diagnóstico","О программе и диагностика","關於與診斷"],
    "收起态":["Minimiert","Collapsed","Contraído","Réduit","מכווץ","折りたたみ","접힘","Recolhido","Свёрнуто","收起態"],
    "展开面板":["Erweitertes Panel","Expanded panel","Panel expandido","Panneau développé","לוח מורחב","展開パネル","확장 패널","Painel expandido","Развёрнутая панель","展開面板"],
    "事件与横幅":["Ereignisse & Banner","Events & banners","Eventos y banners","Événements et bannières","אירועים וכרזות","イベントとバナー","이벤트 및 배너","Eventos e banners","События и баннеры","事件與橫幅"],
    "用量规则":["Nutzungsregeln","Usage rules","Reglas de uso","Règles d’utilisation","כללי שימוש","使用量ルール","사용량 규칙","Regras de uso","Правила использования","用量規則"],
    "系统":["System & Geräte","System & devices","Sistema y dispositivos","Système et appareils","מערכת ומכשירים","システムとデバイス","시스템 및 기기","Sistema e dispositivos","Система и устройства","系統與裝置"],
    "事件音效":["Ereignistöne","Event sounds","Sonidos de eventos","Sons d’événement","צלילי אירועים","イベント音","이벤트 소리","Sons de eventos","Звуки событий","事件音效"],
    "管理与静默":["Verwaltung & Ruhezeit","Manage & quiet hours","Gestión y silencio","Gestion et silence","ניהול ושעות שקט","管理と静音","관리 및 무음","Gerenciar e silenciar","Управление и тишина","管理與靜默"],
    "隐私与稳定性":["Datenschutz & Stabilität","Privacy & stability","Privacidad y estabilidad","Confidentialité et stabilité","פרטיות ויציבות","プライバシーと安定性","개인정보 및 안정성","Privacidade e estabilidade","Приватность и стабильность","隱私與穩定性"],
    "Codex 接入管理":["Codex-Anbindung","Codex integration","Integración de Codex","Intégration Codex","חיבור Codex","Codex 接続管理","Codex 연결 관리","Integração Codex","Интеграция Codex","Codex 接入管理"],
    "玻璃外观":["Glasoptik","Glass appearance","Aspecto de vidrio","Aspect du verre","מראה זכוכית","ガラスの外観","유리 모양","Aparência do vidro","Вид стекла","玻璃外觀"],
    "清透":["Klar","Clear","Claro","Transparent","שקוף","クリア","투명","Transparente","Прозрачный","清透"],
    "均衡":["Ausgewogen","Balanced","Equilibrado","Équilibré","מאוזן","バランス","균형","Equilibrado","Сбалансированный","均衡"],
    "深色":["Dunkel","Dark","Oscuro","Sombre","כהה","ダーク","어두움","Escuro","Тёмный","深色"],
    "搜索设置":["Einstellungen suchen","Search settings","Buscar ajustes","Rechercher des réglages","חיפוש הגדרות","設定を検索","설정 검색","Buscar ajustes","Поиск настроек","搜尋設定"],
    "设置":["Einstellungen","Settings","Ajustes","Réglages","הגדרות","設定","설정","Ajustes","Настройки","設定"],
    "本地设置":["Lokale Einstellungen","Local settings","Ajustes locales","Réglages locaux","הגדרות מקומיות","ローカル設定","로컬 설정","Ajustes locais","Локальные настройки","本機設定"],
    "拖动时抑制展开":["Beim Ziehen nicht öffnen","Suppress opening while dragging","No abrir al arrastrar","Ne pas ouvrir pendant le glisser","מניעת פתיחה בזמן גרירה","ドラッグ中は開かない","드래그 중 열지 않기","Não abrir ao arrastar","Не открывать при перетаскивании","拖曳時抑制展開"],
    "按住鼠标按钮时，不因悬停而展开。":["Bei gedrückter Maustaste nicht durch Überfahren öffnen.","Do not open on hover while the mouse button is held.","No abrir al pasar el puntero con el botón pulsado.","Ne pas ouvrir au survol si le bouton est enfoncé.","אין לפתוח בריחוף כאשר לחצן העכבר לחוץ.","マウスボタンを押している間はホバーで開きません。","마우스 버튼을 누르는 동안 호버로 열지 않습니다.","Não abrir ao passar o cursor com o botão pressionado.","Не открывать при наведении с нажатой кнопкой мыши.","按住滑鼠按鈕時，不因懸停而展開。"],
    "Codex 审批音效策略":["Ton für Codex-Freigaben","Codex approval sound policy","Política de sonido de aprobación de Codex","Politique sonore des approbations Codex","מדיניות צליל אישור Codex","Codex 承認音の設定","Codex 승인 소리 정책","Política de som de aprovação do Codex","Политика звука одобрения Codex","Codex 審批音效策略"],
    "用量系统横幅 / 通知权限":["Nutzungsbanner / Mitteilungsrechte","Usage banners / notification permission","Avisos de uso / permiso de notificación","Bannières d’utilisation / autorisation de notification","כרזות שימוש / הרשאת התראות","使用量バナー／通知許可","사용량 배너 / 알림 권한","Banners de uso / permissão de notificação","Баннеры использования / разрешение уведомлений","用量系統橫幅／通知權限"],
    "内存重启":["Neustart bei hoher Speichernutzung","Memory restart","Reinicio por memoria","Redémarrage en cas de mémoire élevée","הפעלה מחדש עקב זיכרון","メモリ使用量による再起動","메모리 재시작","Reinício por memória","Перезапуск при нехватке памяти","記憶體重新啟動"],
    "屏幕镜像时静默":["Bei Bildschirmspiegelung stumm","Mute during display mirroring","Silenciar al duplicar pantalla","Silence pendant la recopie vidéo","השתקה בעת שיקוף מסך","画面ミラーリング中は消音","화면 미러링 중 음소거","Silenciar durante o espelhamento","Без звука при дублировании экрана","螢幕鏡像時靜默"],
    "仅检测 macOS 显示器镜像；不检测一般录屏或屏幕共享。":["Nur macOS-Bildschirmspiegelung; keine allgemeine Bildschirmaufnahme oder -freigabe.","Detects only macOS display mirroring, not general recording or screen sharing.","Solo detecta la duplicación de pantalla de macOS, no la grabación ni la compartición general.","Détecte uniquement la recopie macOS, pas l’enregistrement ou le partage d’écran général.","מזהה רק שיקוף מסך של macOS, לא הקלטה או שיתוף מסך רגילים.","macOS の画面ミラーリングのみを検出し、一般の録画・画面共有は検出しません。","macOS 화면 미러링만 감지하며 일반 녹화나 화면 공유는 감지하지 않습니다.","Detecta apenas o espelhamento do macOS, não gravações ou compartilhamento de tela em geral.","Определяет только дублирование экрана macOS, а не обычную запись или демонстрацию.","僅偵測 macOS 顯示器鏡像；不偵測一般錄影或螢幕共享。"],
    "隐藏收起态活动文字":["Aktivitätstext im minimierten Zustand ausblenden","Hide collapsed activity text","Ocultar texto de actividad contraído","Masquer le texte d’activité réduit","הסתרת טקסט פעילות במצב מכווץ","折りたたみ時の活動テキストを非表示","접힌 상태의 활동 텍스트 숨기기","Ocultar texto de atividade recolhido","Скрыть текст активности в свёрнутом виде","隱藏收起態活動文字"],
    "隐藏工具与活动文字，保留真实状态与品牌。":["Werkzeug- und Aktivitätstext ausblenden; Status und Marke bleiben sichtbar.","Hide tool and activity text; retain actual status and brand.","Oculta herramientas y actividad; conserva estado y marca reales.","Masque les outils et l’activité ; conserve l’état et la marque réels.","מסתיר כלי עבודה וטקסט פעילות, אך משאיר מצב ומותג אמיתיים.","ツールと活動テキストを非表示にし、実際の状態とブランドを保持します。","도구 및 활동 텍스트를 숨기되 실제 상태와 브랜드는 유지합니다.","Oculta ferramentas e atividade, mantendo estado e marca reais.","Скрывает текст инструментов и активности, сохраняя статус и бренд.","隱藏工具與活動文字，保留真實狀態與品牌。"],
    "菜单栏百分比口径":["Prozentanzeige in Menüleiste","Menu bar percentage format","Formato de porcentaje de la barra de menús","Format des pourcentages de la barre des menus","תצוגת אחוזים בשורת התפריטים","メニューバーの割合表示","메뉴 막대 백분율 표시","Formato de porcentagem da barra de menus","Формат процентов в строке меню","選單列百分比口徑"],
    "显示此来源的用量明细页，不改变今日总用量。":["Detailansicht dieser Quelle anzeigen; heutige Gesamtnutzung bleibt unverändert.","Show this source’s usage details without changing today’s total.","Mostrar detalles de esta fuente sin cambiar el total de hoy.","Afficher les détails de cette source sans modifier le total du jour.","הצגת פרטי השימוש של מקור זה בלי לשנות את הסכום היומי.","このソースの使用量詳細を表示します。本日の合計は変わりません。","이 소스의 사용량 상세를 표시하며 오늘의 합계는 변경하지 않습니다.","Mostra os detalhes desta fonte sem alterar o total de hoje.","Показывает детали источника, не изменяя сегодняшний итог.","顯示此來源的用量明細頁，不改變今日總用量。"],
  ]
  static func lookup(_ title:String,language:String)->String? {
    guard let index = languages.firstIndex(of:language), let row = rows[title], row.indices.contains(index) else { return nil }
    return row[index]
  }
}
