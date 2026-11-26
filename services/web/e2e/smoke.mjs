/**
 * 前端无头冒烟测试（puppeteer-core + 本机 Chrome）：
 *   WEB_URL=http://localhost:8088 CHROME=/usr/bin/google-chrome npm run e2e
 * 步骤：打开页面 → 商品表加载（含相似推荐）→ 填数量下单 → 订单详情出现 created
 *      → 点击“模拟支付成功” → 轮询直到状态变为 paid → 时间线含 created→paid
 *      → 搜索“鼠标”只剩匹配商品 → 选“数码”类目 → 截图
 * puppeteer API：https://pptr.dev/api
 */
import puppeteer from 'puppeteer-core';

const url = process.env.WEB_URL ?? 'http://localhost:8088';
const browser = await puppeteer.launch({
  executablePath: process.env.CHROME ?? '/usr/bin/google-chrome',
  headless: true,
  args: ['--no-sandbox', '--disable-dev-shm-usage'],
});
const fail = async (m) => { console.error('E2E FAIL:', m); await browser.close(); process.exit(1); };
try {
  const page = await browser.newPage();
  page.on('pageerror', (e) => console.error('pageerror:', e.message));
  await page.setViewport({ width: 1400, height: 900 });
  await page.goto(url, { waitUntil: 'networkidle0' });

  await page.waitForSelector('[data-testid=products] tbody tr', { timeout: 10_000 });
  const rows = await page.$$eval('[data-testid=products] tbody tr', (r) => r.length);
  console.log(`products rows: ${rows}`);

  const qty = await page.$('[data-testid=qty-KB-001]');
  await qty.click({ clickCount: 3 });
  await qty.type('2');
  await page.click('[data-testid=place-order]');

  await page.waitForSelector('[data-testid=order-status]', { timeout: 10_000 });
  console.log('order placed, status:', await page.$eval('[data-testid=order-status]', (e) => e.textContent));
  console.log('order total:', await page.$eval('[data-testid=order-total]', (e) => e.textContent));

  await page.click('[data-testid=pay-ok]');
  await page.waitForFunction(
    () => document.querySelector('[data-testid=order-status]')?.textContent === 'paid', { timeout: 15_000 });
  const timeline = await page.$$eval('[data-testid=timeline] li', (l) => l.map((x) => x.textContent));
  console.log('timeline:', timeline);
  if (!timeline.some((t) => t.includes('created → paid'))) await fail('timeline missing created → paid');

  // 搜索：输入关键词后表格只剩名称包含该词的商品（BFF searchProducts，bigram 索引预筛 + ILIKE 复核）
  await page.type('[data-testid=search]', '鼠标');
  await page.waitForFunction(() => {
    const names = [...document.querySelectorAll('[data-testid=products] tbody tr td:nth-child(2)')].map((td) => td.textContent);
    return names.length > 0 && names.every((n) => n.includes('鼠标'));
  }, { timeout: 10_000 });
  console.log('search 鼠标 rows:', await page.$$eval('[data-testid=products] tbody tr', (r) => r.length));
  await page.$eval('[data-testid=search]', (e) => { e.select(); });
  await page.keyboard.press('Backspace');
  // 类目：选“数码”一级类目，表格按类目分页加载
  await page.select('[data-testid=category]', 'digital');
  await page.waitForSelector('[data-testid=products] tbody tr', { timeout: 10_000 });
  console.log('category digital rows:', await page.$$eval('[data-testid=products] tbody tr', (r) => r.length));

  await page.waitForSelector('[data-testid=tasks] table tr', { timeout: 10_000 });
  const out = process.env.SCREENSHOT ?? '/tmp/simple-web-e2e.png';
  await page.screenshot({ path: out, fullPage: true });
  console.log(`E2E OK (screenshot: ${out})`);
} catch (e) {
  await fail(e.message);
}
await browser.close();
