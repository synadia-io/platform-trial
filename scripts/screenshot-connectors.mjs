// Usage: node screenshot-connectors.mjs <output dir> <connector page path> <name>=<connector id>...
//
// Reads ADMIN_PASSWORD from the environment. Control Plane V2 in standalone
// mode does not show a login form.

import { mkdir } from 'node:fs/promises'
import { chromium } from 'playwright'

const baseURL = process.env.CP_URL ?? 'http://localhost:8080'
const logTimeout = Number(process.env.LOG_TIMEOUT_MS ?? 90_000)
const [outDir, connectorPagePath, ...connectors] = process.argv.slice(2)

await mkdir(outDir, { recursive: true })

const browser = await chromium.launch()
const page = await browser.newPage({ baseURL, viewport: { width: 1440, height: 1000 }, colorScheme: 'dark' })

await page.goto('/')
await page.waitForLoadState('networkidle')
if (page.url().includes('/login')) {
  await page.locator('input[name="identifier"], input[name="username"]').fill('admin')
  await page.locator('input[name="password"]').fill(process.env.ADMIN_PASSWORD)
  await page.getByRole('button', { name: /^Sign in/ }).first().click()
  await page.waitForURL((url) => !url.pathname.startsWith('/login'))
}

const logLine = /\b\d{4}[-/]\d{2}[-/]\d{2}[T ]\d{2}:\d{2}:\d{2}/

let missing = 0
for (const arg of connectors) {
  const [name, id] = arg.split('=')
  await page.goto(`${connectorPagePath}/${id}`)
  try {
    await Promise.any([page, page.frameLocator('iframe').first()].map((root) =>
      root.getByText(logLine).first().waitFor({ timeout: logTimeout })))
    await page.waitForTimeout(2_000)
  } catch {
    missing++
    console.error(`No logs for ${name} (${id}) after ${logTimeout / 1000}s`)
  }
  const path = `${outDir}/${name}.png`
  await page.screenshot({ path, fullPage: true })
  console.log(`Saved ${path}`)
}

await browser.close()
process.exit(missing > 0 ? 1 : 0)
