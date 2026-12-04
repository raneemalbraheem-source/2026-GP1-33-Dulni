String normalizeVoiceCommand(String text) => text
    .replaceAll(RegExp(r'[\u064B-\u065F\u0670\u0640]'), '')
    .replaceAll(RegExp('[أإآ]'), 'ا')
    .replaceAll(RegExp(r'[.,،؛!؟?:;"()\[\]{}]'), ' ')
    .trim()
    .replaceAll(RegExp(r'\s+'), ' ')
    .toLowerCase();

bool isVoiceYes(String command) => const {
  'نعم',
  'اي',
  'ايه',
  'ايوه',
  'ايوة',
  'اجل',
  'موافق',
  'صح',
  'صحيح',
}.contains(command);

bool isVoiceNo(String command) =>
    const {'لا', 'لالا', 'لا لا', 'الغاء', 'غير موافق'}.contains(command);
