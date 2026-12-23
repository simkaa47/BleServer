#include <BLEDevice.h>
#include <BLE2901.h>
#include <BLE2902.h>
#include "modbus.h"
#include "adc_module.h"

/**Defines*/
#define DEVICE_NAME "Idensity_BLE2"
#define SERVICE_1_UUID "d973f2e0-b19e-11e2-9e96-0800200c9a66"
#define CHARACTERISTIC_1_UUID "d973f2e2-b19e-11e2-9e96-0800200c9a66"
#define CHARACTERISTIC_2_UUID "d973f2e1-b19e-11e2-9e96-0800200c9a66"
#define CHARACTERISTIC_3_UUID "d973f2e3-b19e-11e2-9e96-0800200c9a66"

#define CHUNK_SIZE 512



extern uint8_t modbus_response_buffer[250];
extern TMeas_Proc_Data_Struct meas_proc_data_ready_strct[2];
extern THV_Module_Telemetry_Struct hv_module_telemetry_strct;
extern TTemp_Module_Telemetry_Struct temp_module_telemetry_strct;

/*RSSI*/
#define BLE_RSSI_NONE 127
#define BLE_RSSI_PERIOD_MS 1000

// RSSI соединения BLE, дБм: входной регистр 56, как в прошивке BDP060301. 127 - нет данных
volatile int8_t ble_rssi = BLE_RSSI_NONE;
static volatile bool ble_client_connected = false;
static esp_bd_addr_t ble_client_addr;

// Ответ на esp_ble_gap_read_rssi() приходит событием GAP
static void bleGapEventHandler(esp_gap_ble_cb_event_t event, esp_ble_gap_cb_param_t *param) {
  if (event == ESP_GAP_BLE_READ_RSSI_COMPLETE_EVT) {
    ble_rssi = (ble_client_connected && param->read_rssi_cmpl.status == ESP_BT_STATUS_SUCCESS)
                 ? param->read_rssi_cmpl.rssi
                 : BLE_RSSI_NONE;
  }
}

/*Callbacks*/
class MyServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer *pServer) {
    digitalWrite(2, HIGH);
    Serial.println("Client connected");
  }

  // Адрес клиента нужен для чтения RSSI
  void onConnect(BLEServer *pServer, esp_ble_gatts_cb_param_t *param) {
    memcpy(ble_client_addr, param->connect.remote_bda, sizeof(esp_bd_addr_t));
    ble_client_connected = true;
  }

  void onDisconnect(BLEServer *pServer) {
    ble_client_connected = false;
    ble_rssi = BLE_RSSI_NONE;
    digitalWrite(2, LOW);
    Serial.println("Client disconnected");
    BLEDevice::startAdvertising();
  }
};

class MyCharacteristicsCallbacksRw : public BLECharacteristicCallbacks {
private:
  BLECharacteristic *pReadCharacteristic;

public:
  MyCharacteristicsCallbacksRw(BLECharacteristic *pReadChar) {
    pReadCharacteristic = pReadChar;
  }

  void sendChunked(BLECharacteristic *ch, uint8_t *data, int totalLen) {
    int offset = 0;

    while (offset < totalLen) {
      int len = min(CHUNK_SIZE, totalLen - offset);

      ch->setValue(data + offset, len);
      ch->notify();

      offset += len;
    }
  }


  void onWrite(BLECharacteristic *pCharacteristic) {
    // Получаем длину этих данных
    size_t receivedLength = pCharacteristic->getLength();
    uint8_t *receivedData = pCharacteristic->getData();
    // Проверяем, что данные не пустые
    if (receivedData != nullptr && receivedLength > 0) {
      Serial.print("Received data of length: ");
      Serial.println(receivedLength);
      // Вы можете распечатать данные для отладки
      Serial.print("Received bytes: ");
      for (int i = 0; i < receivedLength; i++) {
        Serial.print(receivedData[i], HEX);
        Serial.print(" ");
      }
      Serial.println();
      int result = modBusRTUincomingPacketParse(receivedData, receivedLength);
      if (result >= 0) {
        result = modBusRTUoutgoingPacketProcess(result);
        Serial.print("Modbus result: ");
        Serial.print(result);
        Serial.println(" bytes");
        sendChunked(pReadCharacteristic, modbus_response_buffer, result);
      }

    } else {
      Serial.println("Received empty data.");
    }
  }


  void onRead(BLECharacteristic *pCharacteristic) {
    uint32_t currentMilis = millis() / 1000;
    pCharacteristic->setValue(currentMilis);
    Serial.println(currentMilis);
  }
};
BLECharacteristic *pCharacteristic;


void setup() {
  pinMode(2, OUTPUT);
  // put your setup code here, to run once:
  Serial.begin(9600);
  Serial.print("ESP32 BLE Server beginning...");

  //initialize device
  BLEDevice::init((String(DEVICE_NAME) + "BDP060301").c_str());
  BLEDevice::setCustomGapHandler(bleGapEventHandler);
  //BLEDevice::setMTU(23);


  // Create server
  BLEServer *pServer = BLEDevice::createServer();
  pServer->setCallbacks(new MyServerCallbacks());

  BLEAdvertising *pAdvertising = pServer->getAdvertising();
  pAdvertising->addServiceUUID(BLEUUID(SERVICE_1_UUID));

  //Services
  BLEService *pService = pServer->createService(SERVICE_1_UUID);

  //Characteristics
  BLECharacteristic *pCharacteristicRead = pService->createCharacteristic(
    CHARACTERISTIC_2_UUID,
    BLECharacteristic::PROPERTY_READ | BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_NOTIFY);

  BLECharacteristic *pCharacteristicSpectrum = pService->createCharacteristic(
    CHARACTERISTIC_3_UUID, BLECharacteristic::PROPERTY_NOTIFY);

  BLECharacteristic *pCharacteristicWrite = pService->createCharacteristic(
    CHARACTERISTIC_1_UUID,
    BLECharacteristic::PROPERTY_WRITE);

  //pCharacteristic = pCharacteristicRead;

  pCharacteristicWrite->setCallbacks(new MyCharacteristicsCallbacksRw(pCharacteristicRead));

  // // Descriptors
  // BLE2902 *descriptor_2901 = new BLE2902();
  // //descriptor_2901->setDescription("Time");
  // pCharacteristicRead->addDescriptor(descriptor_2901);

  pCharacteristicRead->addDescriptor(new BLE2902());


  pService->start();

  //Start advertising
  pAdvertising->start();
}
uint32_t currentMilis1 = 0;
uint32_t rssiRequestMilis = 0;

void loop() {
  delay(100);
  currentMilis1 = millis();
  // RSSI клиента раз в секунду, как в прошивке
  if (ble_client_connected && (currentMilis1 - rssiRequestMilis) >= BLE_RSSI_PERIOD_MS) {
    esp_bd_addr_t addr;
    memcpy(addr, ble_client_addr, sizeof addr);
    rssiRequestMilis = currentMilis1;
    esp_ble_gap_read_rssi(addr);
  }
  meas_proc_data_ready_strct[0].counter = 23748.7 + currentMilis1 % 12 + (float(currentMilis1 % 7) / 10);
  hv_module_telemetry_strct.v_out = 900.0 + float(currentMilis1 % 13) / 10;
  temp_module_telemetry_strct.t_int = 31.4 + float(currentMilis1 % 13) / 10;
  meas_proc_data_ready_strct[0].phys_vals[0] = 1.23 + (float(currentMilis1 % 3) / 10);
  meas_proc_data_ready_strct[0].phys_val_complete_aver = 1.23 + (float(currentMilis1 % 3) / 40);
  meas_proc_data_ready_strct[0].meas_in_progress = 1;
  meas_proc_data_ready_strct[1].phys_vals[0] = 1.46 + (float(currentMilis1 % 5) / 10);
  meas_proc_data_ready_strct[1].phys_val_complete_aver = 1.46 + (float(currentMilis1 % 5) / 50);
  meas_proc_data_ready_strct[1].meas_in_progress = 0;
  meas_proc_data_ready_strct[1].meas_ndx = 1;
}
