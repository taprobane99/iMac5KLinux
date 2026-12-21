.. _MMIOTrace.rst:

Setting up VFIO Trace of BRCM Drivers
*************************************

.. note::
   Based on the original guide at https://github.com/sonals/macbookpro14-3/blob/master/doc/MMIOTrace.rst, updated in 2026 for obtaining BCM43602 Wi-Fi firmware via MMIO tracing.

Test System
===========

Product Name
   iMac17,1

BIOS/UEFI Version
   170.0.0.0.0

Linux
   Ubuntu 26.10

Pre-requisite Installs
======================

::

	sudo apt install 7zip ovmf virt-manager qemu-system-x86

Downloads
=========

Windows10
---------

Download Windows10 ISO from the following site after specifying the edition "Windows 10" and Language (in the next page)
https://www.microsoft.com/en-us/software-download/windows10ISO

Brigadier
---------

Brigadier is a tool that will be used to download BootCamp in the next step. Run the updated Brigadier script from:
https://github.com/timsutton/brigadier/issues/128

Download and Extract BootCamp
-----------------------------

Download BootCamp using the updated Brigadier script. Use iMac17,1 even if you have a different iMac::

  ./brigadier --model iMac17,1 -o /tmp/

Now look for BootCampESD.pkg in the /tmp directory::

  find /tmp -name BootCampESD.pkg

Extract the payload from pkg which should produce a file named Payload~::

  7z x BootCampESD.pkg

Now extract the dmg file from Payload~ which should produce a file called Library/Application Support/BootCamp/WindowsSupport.dmg::

  cpio -i -d < Payload~

Next extract Broadcom Windows wireless drivers from WindowsSupport.dmg and verify its contents::

  cd "Library/Application Support/BootCamp"
  7z x WindowsSupport.dmg
  ls -lah BootCamp/Drivers/Broadcom/Broadcom*
  7z l BootCamp/Drivers/Broadcom/BroadcomWirelessWin8x64.exe

Install Windows10 VM
====================

Virt-manager Configuration
--------------------------

Start virt-manager using ``sudo virt-manager`` and click on **Create a new virtual machine** icon in the toolbar. In Step 1 select *Local install media*,
select the Windows10 ISO downloaded before, untick auto-detect, type ``Microsoft Windows 10`` in the box above, and double click on its entry in the pop up list. In Step 5 of *Create a new virtual machine* check the box for
*Customize configuration before install*. Select Yes if asked to correct search permissions. Please select **Q35** for Chipset and **UEFI** for Firmware. If you
cannot see the UEFI option please install the ovmf package for your distribution.

Install Windows10
-----------------

Go through the prompts and install Windows10. Boot to desktop.

Copy the Broadcom Wireless Drivers (``BootCamp/Drivers/Broadcom/BroadcomWirelessWin8x64.exe``) onto a USB stick and use **Redirect USB device** in virt-manager to transfer them into the Windows10 VM.

Attach Broadcom PCIe Wireless Device to Windows10 VM
----------------------------------------------------

Click on the blue **i** icon in the virt-manager toolbar to open **Show virtual hardware details** Wizard.

Click on *Add Hardware* button.

Click on *PCI Host Device*.

Select *BCM43602 802.11ac Wireless LAN SoC*.

Select *Yes* when prompted to make hardware available on next shutdown. Reboot the VM for the PCI pass through to finish.

Locate the ``BroadcomWirelessWin8x64.exe`` that was copied in
the earlier step and execute the file. Go through the driver installation process.

Now run https://github.com/taprobane99/iMac5KLinux/blob/main/WiFi/capture-brcmfmac43602-nvram.sh
