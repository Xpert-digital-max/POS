param([string]$JobPath, [switch]$ListPrinters)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
Add-Type -AssemblyName System.Drawing
if ($ListPrinters) {
    $names = @([System.Drawing.Printing.PrinterSettings]::InstalledPrinters | ForEach-Object { [string]$_ })
    ConvertTo-Json -InputObject $names -Compress
    exit 0
}
$job = Get-Content -LiteralPath $JobPath -Raw -Encoding UTF8 | ConvertFrom-Json
$image = [System.Drawing.Bitmap]::new([string]$job.imagePath)
try {
    if ($job.destination.type -eq 'lan') {
        Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.IO;
public static class NpxRaster {
  public static byte[] Encode(Bitmap image) {
    using(var data = new MemoryStream()) {
      data.Write(new byte[]{27,64,27,97,0},0,5);
      int bytes = (image.Width+7)/8;
      // Small stripes avoid overflowing a POS80 receive buffer.
      for(int top=0;top<image.Height;top+=128) {
        int h=Math.Min(128,image.Height-top);
        byte[] head={29,118,48,0,(byte)(bytes%256),(byte)(bytes/256),(byte)(h%256),(byte)(h/256)};
        data.Write(head,0,head.Length);
        for(int y=top;y<top+h;y++) for(int x=0;x<bytes;x++) {
          byte value=0;
          for(int bit=0;bit<8;bit++) {int px=x*8+bit;if(px>=image.Width)continue;Color c=image.GetPixel(px,y);if((c.R*299+c.G*587+c.B*114)<160000)value|=(byte)(128>>bit);}
          data.WriteByte(value);
        }
      }
      data.Write(new byte[]{10,10,10,29,86,1},0,6);
      return data.ToArray();
    }
  }
}
'@
        $bytes = [NpxRaster]::Encode($image)
        $client = [System.Net.Sockets.TcpClient]::new()
        try {
            $connect = $client.ConnectAsync([string]$job.destination.ip, [int]$job.destination.port)
            if (-not $connect.Wait(5000)) { throw 'LAN printer connection timed out' }
            $connect.GetAwaiter().GetResult()
            $stream = $client.GetStream()
            $stream.WriteTimeout = 15000
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush()
        } finally { $client.Dispose() }
    } elseif ($job.destination.type -eq 'usb') {
        $doc = [System.Drawing.Printing.PrintDocument]::new()
        try {
            $doc.PrinterSettings.PrinterName = [string]$job.destination.name
            if (-not $doc.PrinterSettings.IsValid) { throw 'Windows printer not found. Check the USB printer name.' }
            $doc.PrintController = [System.Drawing.Printing.StandardPrintController]::new()
            $doc.DocumentName = 'NPX POS receipt'
            $doc.DefaultPageSettings.Margins = [System.Drawing.Printing.Margins]::new(0,0,0,0)
            $offset = @{ y = 0 }
            $doc.add_PrintPage({
                param($sender, $e)
                # Respect the configured Windows driver paper width and paginate long receipts.
                $width = [single][Math]::Min(283, $e.PageSettings.PrintableArea.Width)
                $scale = $width / $image.Width
                $sourceHeight = [int][Math]::Min($image.Height - $offset.y, [Math]::Floor($e.PageSettings.PrintableArea.Height / $scale))
                if ($sourceHeight -lt 1) { throw 'Invalid printer paper size. Select an 80mm paper form.' }
                $dest = [System.Drawing.RectangleF]::new(0,0,$width,($sourceHeight * $scale))
                $src = [System.Drawing.RectangleF]::new(0,$offset.y,$image.Width,$sourceHeight)
                $e.Graphics.DrawImage($image,$dest,$src,[System.Drawing.GraphicsUnit]::Pixel)
                $offset.y += $sourceHeight
                $e.HasMorePages = $offset.y -lt $image.Height
            })
            $doc.Print()
        } finally { $doc.Dispose() }
    } else { throw 'Unsupported printer destination' }
    Write-Output 'sent'
} finally { $image.Dispose() }
