¹# Moto05
This is a program to flash original Android 
in Motorola G05. Is for Linux (mint)
the programs needs to be installed in the
folder where the img are.
Uno program is to check the integrity of files to flash according the key. And to check current structure of the phone. Where are placed and the order to flash.Must be run with sudo and passing the attributes to all involved files with chmod + . Also must be run in bootloaderD this is 
must have developer permission OEM unlock and UsB debugging on. Then adb devices , adb reboot recovery, the manually with +-!Vol keys select fastboot and press power. After that press the check program. If all is ok can be used the flash because order to flash and integrity of files are correct.
Program have two antumbra, one must be in the directory that are flash program and img files. the other is included into the tanuki directory and only read. Despite of the same name are different. keep them as it is.
Then must be put power of in the options and await 5 seconds. Unplug the phone and await the seconds. 
Then run the flash. The flash will make a copy of boot0 and boot1 prior to flash and check it against the new img to flash, if are different will request confirmation to proceed. This sftr gain fastboot flash permission.
The program to flash must be stared with phone off and unplugged, when computer request, plug the phone.
IS IMPORTANT THE STRUCTURE OF THE PROGRAM MUST HAVE A DIRECTORY FOR EXAMPLE /moto05/ IN IT MUST HAVE TWO DIRECTORIES ONE WITH THE FILES TO FLASH AND THE CHECK PROGRAM AND FLASH PROGRAM OTHER FOR THE TANUKI PROGRAM USED TO FLASH SO THIS MUST BE UNZIPPED INTO /moto05/ AND NOT IN THE IMG DIRECTORY.
IS UNFINISHED I HAVE PROBLEMS WITH THE HAND SHAKE, THE COMPUTER DON'T RECOGNIZE THE VENDOR ADDRESS TO REACH PROCESSOR AND ONLY TAKE CAHRGE ADDRESS AND WAKE UP ADDRESS. CAN BE BECAUSE OF CABLE AND LOW CURRENT OF IDLE SLEEP MODE. I HAVE TO CHANGE THE CABLE.
